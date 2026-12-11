<#
  moss-gen.ps1 - MOSS-Image generation entry point for ComfyUI.

  Talks ONLY to ComfyUI (default 127.0.0.1:8188).
  Output goes to .\MOSS-Picture\<summary>_<NNN>.png

  Environment variables:
    COMFY_ROOT   ComfyUI install directory     (auto-detected, else required)
    COMFY_PY     python.exe used to launch it  (default <COMFY_ROOT>\venv\Scripts\python.exe)
    COMFY_PORT   ComfyUI port                  (default 8188)

  Usage:
    .\moss-gen.ps1 -Action status
    .\moss-gen.ps1 -Action start
    .\moss-gen.ps1 -Action gen -Prompt "a cat" -Summary test
    .\moss-gen.ps1 -Action stop

  Pure ASCII on purpose (no BOM/GBK hazard).
#>
param(
  [ValidateSet('status', 'start', 'stop', 'gen', 'edit', 'models', 'probe')]
  [string]$Action = 'status',

  [string]$Prompt = '',
  [string]$Negative = 'nsfw, worst quality, bad anatomy, watermark, jpeg artifact',

  # -Layout: layout control. Pass a JSON string, @path, or a plain path to a .json
  # file. Shapes the positive prompt into the exact MOSS-Image layout payload
  # (abs_centralized / yxyx) so boxes actually pin the elements down.
  [string]$Layout = '',

  # -InitImage: img2img / polish. The file is copied into ComfyUI's input dir and
  # encoded with the MOSS VAE instead of an empty latent. -Denoise controls how
  # much is repainted (0.35 keeps the layout, 0.8 rebuilds most of it).
  [string]$InitImage = '',
  [double]$Denoise = 0.6,

  # -DepthMap / -ColorMap: structural control. Give a depth map (grayscale, white =
  # near camera) or a flat colour-block image; the script loads MOSS's colour/depth
  # adapter LoRA and pins composition to that map. Control mode switches to the
  # standard 25-step / CFG 2.5 recipe and drops the DMD LoRA (not validated together).
  [string]$DepthMap = '',
  [string]$ColorMap = '',
  [double]$CtrlStrength = 1.0,
  [double]$CtrlEnd = 1.0,

  # -Action edit: reference-image editing. -InitImage is the picture to change and
  # -Prompt is the instruction ("把领带改成深红色"). The edit LoRA reads the source
  # through the Qwen3.5 vision tower, so the layout survives and only the asked part
  # moves; this is NOT img2img and ignores -Denoise (it always starts from noise).
  # Requires a ComfyUI build with TextEncodeMOSSImageEdit (0.44.0+).
  [string]$EditLora = 'moss_image_edit_lora_rank_64_bf16.safetensors',
  [ValidateSet('Moss-Image-Edit', 'ai-toolkit', 'ai-toolkit (kv_cache off)')]
  [string]$EditFormat = 'Moss-Image-Edit',
  [double]$EditStrength = 1.0,
  [double]$EditImageStrength = 1.0,

  # -ExtraRef: more reference images for -Action edit (the same subject from other
  # angles). The autogrow input takes up to 10 images: image_0 is -InitImage and
  # image_1.. follow -ExtraRef in order, so consistency is held by pixels not luck.
  [string[]]$ExtraRef = @(),

  # -Tile: tile control (MOSS-Image-Tile-Control beta3 residual adapter). Hand it a
  # blurry or upscaled picture and the sampler rebuilds texture and detail while the
  # composition stays pinned. This is the upscale-and-refine path; it generates, it
  # does not copy back the original pixels.
  [string]$Tile = '',
  [string]$TileAdapter = 'moss-tile-control\beta3\epoch2\adapter_model.safetensors',
  [double]$TileStrength = 1.0,
  [double]$TileEnd = 1.0,

  [int]$Width = 1024,
  [int]$Height = 1024,
  [int]$Steps = 25,
  [double]$Cfg = 2.5,
  [int64]$Seed = -1,

  [string]$Sampler = 'er_sde',
  [string]$Scheduler = 'simple',
  [double]$Shift = 0.0,
  [int]$SlgSingleLayer = 22,

  [string]$Summary = 'moss',
  [string]$OutDir = '',

  [string]$Unet = 'moss_image_sft_nvfp4.safetensors',
  [string]$ClipName = 'qwen3.5_9b_w4a8_gptq.safetensors',
  [string]$VaeName = 'flux2-vae_small.safetensors',
  [string]$LoraName = '',
  [double]$LoraStrength = 1.0,
[string[]]$LoraChain = @(),
  [switch]$NoLora,

  # -Spectrum: hidden-state forecasting (ComfyUI-Spectrum-MOSS). Runs the first
  # warmup+guard steps for real, then forecasts the rest. Auto-skips below 20
  # steps (the warmup would eat the whole budget) and in control mode.
  [switch]$NoSpectrum,
  [int]$SpectrumWarmup = 8,
  [int]$SpectrumGuard = 8,
  [switch]$SpectrumDebug,

  # -Qc: after the images are copied to MOSS-Picture, run the QC hook named by
  # the DESK_CLI environment variable (see docs/parameters.md). Opt-in: it costs
  # QcSamples vision calls per image, so use it on the delivery pass, not while
  # scanning poses. -QcAll widens the label set from hard signals to every
  # category. -QcReview calls review.ps1 next to this script when it fails.
  [switch]$Qc,
  [int]$QcSamples = 3,
  [int]$QcMinHits = 2,
  [string]$QcFocus = '',
  [switch]$QcAll,
  [switch]$QcReview,

  [switch]$Force,
  [switch]$NoStart,
  [int]$TimeoutSec = 1800
)

$ErrorActionPreference = 'Stop'

# Emit console output as UTF-8 so a parent process (Node plugin, Python) reads
# Chinese log lines correctly. PowerShell 5.1 otherwise writes the console code
# page (GBK on zh-CN), which a UTF-8 reader shows as mojibake.
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---- environment -----------------------------------------------------------
# COMFY_ROOT wins; otherwise probe the conventional install locations.
function Resolve-ComfyRoot {
  if ($env:COMFY_ROOT) { return $env:COMFY_ROOT }
  $candidates = @('C:\ComfyUI', 'D:\ComfyUI')
  if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'ComfyUI') }
  if ($HOME) { $candidates += (Join-Path $HOME 'ComfyUI') }
  foreach ($c in $candidates) {
    if ($c -and (Test-Path (Join-Path $c 'main.py'))) { return $c }
  }
  return ''
}

$ComfyRoot = Resolve-ComfyRoot
$ComfyPy   = if ($env:COMFY_PY) { $env:COMFY_PY } elseif ($ComfyRoot) { Join-Path $ComfyRoot 'venv\Scripts\python.exe' } else { '' }
$ComfyPort = if ($env:COMFY_PORT) { [int]$env:COMFY_PORT } else { 8188 }
$BaseUrl   = "http://127.0.0.1:$ComfyPort"
$SdPort    = if ($env:SD_PORT)    { [int]$env:SD_PORT }    else { 7860 }

if (-not $ComfyRoot) {
  Write-Host 'ComfyUI install dir not found - set COMFY_ROOT (or COMFY_PY) to the folder containing main.py.' -ForegroundColor Yellow
} elseif (-not (Test-Path $ComfyPy)) {
  Write-Host "ComfyUI python not found: $ComfyPy" -ForegroundColor Yellow
}

if (-not $OutDir) {
  $OutDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'MOSS-Picture'
}

# ---- optional local recipe overlay -----------------------------------------
# <project root>\recipes.local.json may pin your own defaults without editing
# this script. An explicit command-line switch always wins.
$recipePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'recipes.local.json'
if (Test-Path $recipePath) {
  try {
    $recipe = Get-Content $recipePath -Raw -Encoding UTF8 | ConvertFrom-Json
    $bound = $PSBoundParameters.Keys
    if (-not $bound.Contains('Steps')        -and $null -ne $recipe.Steps)        { $Steps = [int]$recipe.Steps }
    if (-not $bound.Contains('Cfg')          -and $null -ne $recipe.Cfg)          { $Cfg = [double]$recipe.Cfg }
    if (-not $bound.Contains('Sampler')      -and $recipe.Sampler)                { $Sampler = [string]$recipe.Sampler }
    if (-not $bound.Contains('Scheduler')    -and $recipe.Scheduler)              { $Scheduler = [string]$recipe.Scheduler }
    if (-not $bound.Contains('LoraName')     -and $recipe.LoraName)               { $LoraName = [string]$recipe.LoraName }
    if (-not $bound.Contains('LoraStrength') -and $null -ne $recipe.LoraStrength) { $LoraStrength = [double]$recipe.LoraStrength }
    if (-not $bound.Contains('LoraChain')    -and $recipe.LoraChain)              { $LoraChain = @($recipe.LoraChain) }
    if (-not $bound.Contains('Negative')     -and $recipe.Negative)               { $Negative = [string]$recipe.Negative }
    if (-not $bound.Contains('Unet')         -and $recipe.Unet)                   { $Unet = [string]$recipe.Unet }
    if (-not $bound.Contains('ClipName')     -and $recipe.ClipName)               { $ClipName = [string]$recipe.ClipName }
    if (-not $bound.Contains('VaeName')      -and $recipe.VaeName)                { $VaeName = [string]$recipe.VaeName }
    Write-Host "recipe: $recipePath" -ForegroundColor DarkGray
  } catch {
    Write-Host "recipe ignored: $($_.Exception.Message)" -ForegroundColor Yellow
  }
}

# ------------------------------- helpers ------------------------------------
function Test-Port {
  param([int]$Port, [int]$TimeoutMs = 700)
  $c = New-Object System.Net.Sockets.TcpClient
  try {
    $iar = $c.BeginConnect('127.0.0.1', $Port, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $false }
    $c.EndConnect($iar)
    return $true
  } catch { return $false } finally { $c.Close() }
}

function Get-VramInfo {
  try {
    $q = & nvidia-smi --query-gpu=memory.used,memory.total,name --format=csv,noheader,nounits 2>$null
    if ($q) {
      $p = $q -split ','
      return "{0} MiB / {1} MiB used  [{2}]" -f $p[0].Trim(), $p[1].Trim(), $p[2].Trim()
    }
  } catch { }
  return 'nvidia-smi unavailable'
}

function Get-ComfyReady {
  try {
    $r = Invoke-RestMethod -Uri "$BaseUrl/system_stats" -TimeoutSec 3
    return $true
  } catch { return $false }
}

function Wait-ComfyReady {
  param([int]$Seconds = 420)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
    if (Get-ComfyReady) { return $true }
    Start-Sleep -Milliseconds 900
  }
  return $false
}

function Show-Models {
  $groups = @{
    'diffusion_models' = @('*.safetensors', '*.sft', '*.gguf')
    'text_encoders'    = @('*.safetensors')
    'vae'              = @('*.safetensors')
    'loras'            = @('*.safetensors')
  }
  if (-not $ComfyRoot) { Write-Host '(models unavailable: COMFY_ROOT not set)' -ForegroundColor DarkYellow; return }
  foreach ($g in $groups.Keys) {
    $p = Join-Path $ComfyRoot "models\$g"
    Write-Host ("[{0}]" -f $g) -ForegroundColor Cyan
    if (-not (Test-Path $p)) { Write-Host '  (missing dir)'; continue }
    $files = Get-ChildItem $p -File | Where-Object { $_.Name -like '*.safetensors' -or $_.Name -like '*.gguf' -or $_.Name -like '*.sft' }
    if (-not $files) { Write-Host '  (empty)'; continue }
    foreach ($f in $files) {
      $tag = ''
      if ($f.Name -like '*.aria2') { $tag = ' [downloading]' }
      "{0,-56} {1,7:N2} GB{2}" -f $f.Name, ($f.Length / 1GB), $tag | Write-Host
    }
    $partial = Get-ChildItem $p -File -Filter '*.aria2' -ErrorAction SilentlyContinue
    if ($partial) {
      foreach ($x in $partial) {
        $target = $x.FullName -replace '\.aria2$', ''
        if (Test-Path $target) {
          "{0,-56} {1,7:N2} GB [IN PROGRESS]" -f (Split-Path $target -Leaf), ((Get-Item $target).Length / 1GB) | Write-Host
        }
      }
    }
  }
}

# ------------------------------- actions ------------------------------------
function Do-Status {
  Write-Host '=== MOSS line (ComfyUI) ===' -ForegroundColor Green
  $alive = Test-Port $ComfyPort
  "port {0}: {1}" -f $ComfyPort, $(if ($alive) { 'UP' } else { 'down' }) | Write-Host
  if ($alive) {
    try {
      $s = Invoke-RestMethod -Uri "$BaseUrl/system_stats" -TimeoutSec 5
      "  comfyui {0} | torch {1} | device {2}" -f $s.system.comfyui_version, $s.system.pytorch_version, $s.devices[0].name | Write-Host
      "  vram_free {0:N0} MiB / total {1:N0} MiB" -f $s.devices[0].vram_free, $s.devices[0].vram_total | Write-Host
    } catch { "  (system_stats failed: $($_.Exception.Message))" | Write-Host }
  }
  Write-Host ''
  Write-Host '=== other GPU consumer (optional) ===' -ForegroundColor Yellow
  $sdAlive = Test-Port $SdPort
  "port {0}: {1}" -f $SdPort, $(if ($sdAlive) { 'UP  (stop it before starting ComfyUI on a small GPU)' } else { 'down' }) | Write-Host
  Write-Host ''
  Write-Host '=== GPU ===' -ForegroundColor DarkGray
  Get-VramInfo | Write-Host
  Write-Host ''
  Show-Models
}

function Do-Start {
  if (Test-Port $ComfyPort) { Write-Host "ComfyUI already UP on $ComfyPort."; return }
  if (-not $ComfyRoot) { throw 'ComfyUI install dir not found. Set COMFY_ROOT to the folder containing main.py.' }
  if (-not (Test-Path $ComfyPy)) { throw "ComfyUI python not found: $ComfyPy (set COMFY_PY)" }
  if ((Test-Port $SdPort) -and -not $Force) {
    throw "Another service is holding port $SdPort. Stop it first, or pass -Force to override (both will compete for VRAM)."
  }
  Write-Host 'starting ComfyUI (first load can take 2-4 min) ...'
  $log = Join-Path $ComfyRoot 'comfy-moss.log'
  $cliArgs = @('main.py', '--port', "$ComfyPort", '--listen', '127.0.0.1',
               '--preview-method', 'none', '--disable-auto-launch', '--fp32-vae')
  $p = Start-Process -FilePath $ComfyPy -ArgumentList $cliArgs -WorkingDirectory $ComfyRoot `
        -RedirectStandardOutput $log -RedirectStandardError (Join-Path $ComfyRoot 'comfy-moss.err.log') `
        -WindowStyle Hidden -PassThru
  "pid $($p.Id), log $log" | Write-Host
  if (Wait-ComfyReady -Seconds 420) {
    Write-Host 'ComfyUI READY.' -ForegroundColor Green
  } else {
    Write-Host 'ComfyUI did NOT become ready. Tail of log:' -ForegroundColor Red
    if (Test-Path $log) { Get-Content $log -Tail 25 }
  }
}

function Do-Stop {
  if (-not $ComfyRoot) { throw 'COMFY_ROOT is not set; refusing to guess which python belongs to ComfyUI.' }
  $procs = Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
           Where-Object { $_.CommandLine -and $_.CommandLine -like "*$ComfyRoot*" }
  if (-not $procs) { Write-Host 'no MOSS ComfyUI process found.'; return }
  foreach ($pr in $procs) {
    "killing pid $($pr.ProcessId)" | Write-Host
    Stop-Process -Id $pr.ProcessId -Force -ErrorAction SilentlyContinue
  }
  Start-Sleep -Seconds 2
  "port $ComfyPort now: $(if (Test-Port $ComfyPort) { 'still UP' } else { 'down' })" | Write-Host
  Get-VramInfo | Write-Host
}

function Get-FreeFile([string]$dir, [string]$summary) {
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $safe = ($summary -replace '[\\/:*?"<>|]', '_').Trim()
  if (-not $safe) { $safe = 'moss' }
  $i = 1
  while ($true) {
    $cand = Join-Path $dir ("{0}_{1:D3}.png" -f $safe, $i)
    if (-not (Test-Path $cand)) { return $cand }
    $i++
  }
}

function Esc-Json {
  param([string]$s)
  return $s.Replace('\', '\\').Replace('"', '\"').Replace("`r", '').Replace("`n", '\n')
}

# Turn a loose layout description into the exact MOSS-Image layout prompt string.
# bbox units are auto-detected per file:
#   max |v| <= 1      -> fraction of width / height
#   max |v| <= 1000   -> 0-1000 relative (the ComfyUI bounding-box convention)
#   otherwise         -> already center-origin pixels, passed through
# Order is [y0, x0, y1, x1]; named x0/y0/x1/y1 keys win when present.
function Convert-LayoutPrompt {
  param([string]$Raw, [int]$W, [int]$H, [string]$FallbackSummary)

  $text = $Raw
  if ($text.StartsWith('@')) { $text = [IO.File]::ReadAllText($text.Substring(1), [Text.Encoding]::UTF8) }
  elseif (Test-Path -LiteralPath $text) { $text = [IO.File]::ReadAllText($text, [Text.Encoding]::UTF8) }
  $o = $text | ConvertFrom-Json

  $summary = $FallbackSummary
  if ($o.summary) {
    if ($o.summary.caption) { $summary = [string]$o.summary.caption } else { $summary = [string]$o.summary }
  }

  $items = @()
  foreach ($it in @($o.items)) {
    if (-not $it) { continue }
    $lbl = 'object'
    if ($it.label) { $lbl = [string]$it.label }
    elseif ($it.text) { $lbl = 'text' }

    if ($null -ne $it.x0) {
      $y0 = [double]$it.y0; $x0 = [double]$it.x0; $y1 = [double]$it.y1; $x1 = [double]$it.x1
    } elseif ($it.bbox) {
      $bb = @($it.bbox)
      if ($bb.Count -lt 4) { continue }
      $y0 = [double]$bb[0]; $x0 = [double]$bb[1]; $y1 = [double]$bb[2]; $x1 = [double]$bb[3]
    } else { continue }

    $mx = [Math]::Abs($y0)
    foreach ($v in @([Math]::Abs($x0), [Math]::Abs($y1), [Math]::Abs($x1))) { if ($v -gt $mx) { $mx = $v } }

    if ($mx -le 1.000001) {
      $sy = [double]$H; $sx = [double]$W; $rel = $true
    } elseif ($mx -le 1000.0001) {
      $sy = [double]$H / 1000.0; $sx = [double]$W / 1000.0; $rel = $true
    } else {
      $sy = 1.0; $sx = 1.0; $rel = $false
    }

    if ($rel) {
      $hy = [Math]::Floor($H / 2); $hx = [Math]::Floor($W / 2)
      $py0 = [int]([Math]::Floor($y0 * $sy) - $hy)
      $px0 = [int]([Math]::Floor($x0 * $sx) - $hx)
      $py1 = [int]([Math]::Ceiling($y1 * $sy) - $hy)
      $px1 = [int]([Math]::Ceiling($x1 * $sx) - $hx)
    } else {
      $py0 = [int][Math]::Floor($y0); $px0 = [int][Math]::Floor($x0)
      $py1 = [int][Math]::Ceiling($y1); $px1 = [int][Math]::Ceiling($x1)
    }

    $seg = '"label":"' + $lbl + '"'
    if ($it.caption) { $seg += ',"caption":"' + (Esc-Json ([string]$it.caption)) + '"' }
    elseif ($it.desc) { $seg += ',"caption":"' + (Esc-Json ([string]$it.desc)) + '"' }
    if ($lbl -eq 'text') {
      $tx = ''
      if ($it.text) { $tx = [string]$it.text }
      $seg += ',"text":"' + (Esc-Json $tx) + '"'
    }
    $seg += ',"bbox":[' + $py0 + ',' + $px0 + ',' + $py1 + ',' + $px1 + ']'
    $items += '{' + $seg + '}'
  }

  $head = '{"summary":{"caption":"' + (Esc-Json ([string]$summary)) + '"},"items":[' + ($items -join ',') + ']'
  return $head + ',"bbox_coord_space":"abs_centralized","bbox_format":"yxyx"}'
}

function Build-Workflow {
  param([int64]$UseSeed)

  $wf = [ordered]@{}

  $positiveText = $Prompt
  if ($Layout) {
    $positiveText = Convert-LayoutPrompt -Raw $Layout -W $Width -H $Height -FallbackSummary $Prompt
    Write-Host "layout prompt: $($positiveText.Length) chars" -ForegroundColor DarkGray
  }

  # -- loaders: native ComfyUI 0.42 nodes, single-file safetensors -----------
  $wf['10'] = @{ class_type = 'UNETLoader';         inputs = @{ unet_name = $Unet; weight_dtype = 'default' }; _meta = @{ title = 'MOSS DiT' } }
  $wf['11'] = @{ class_type = 'CLIPLoader';         inputs = @{ clip_name = $ClipName; type = 'moss_image'; device = 'default' }; _meta = @{ title = 'MOSS TE (Qwen3.5-9B)' } }
  $wf['12'] = @{ class_type = 'VAELoader';          inputs = @{ vae_name = $VaeName }; _meta = @{ title = 'MOSS VAE' } }

  $modelRef = @('10', 0)

  # -- structural control: the colour/depth adapter is itself a LoRA ---------
  $ctrlMode = [bool]($script:DepthMapName -or $script:ColorMapName)
  if ($ctrlMode) {
    $wf['21'] = @{
      class_type = 'LoraLoaderModelOnly'
      inputs = @{ model = $modelRef; lora_name = 'moss_image_color_depth_control.safetensors'; strength_model = 1.0 }
      _meta = @{ title = 'colour/depth adapter' }
    }
    $modelRef = @('21', 0)
  }

  # -- optional 8-step DMD distilled LoRA ------------------------------------
  # The DMD LoRA is an 8-step distillation; pairing it with a 20+ step tile or
  # control run produces a halftone/grid artifact over the whole frame.
  # Those modes therefore run the plain model.
  if (-not $NoLora -and -not $ctrlMode -and -not $script:TileName) {
    $loraList = @()
    if ($LoraChain -and $LoraChain.Count -gt 0) {
      foreach ($spec in $LoraChain) {
        if (-not $spec) { continue }
        $parts = $spec -split ':'
        $lname = $parts[0].Trim()
        if (-not $lname) { continue }
        if ($lname -notmatch '\.safetensors$') { $lname = $lname + '.safetensors' }
        $lstr = $LoraStrength
        if ($parts.Count -gt 1) { $lstr = [double]::Parse($parts[1], [Globalization.CultureInfo]::InvariantCulture) }
        $loraList += @{ name = $lname; strength = $lstr }
      }
    }
    if ($loraList.Count -eq 0 -and $LoraName) {
      $loraList += @{ name = $LoraName; strength = $LoraStrength }
    }
    # NOTE: start well above every fixed node id (13 SLG / 15 shift / 18 decode / 25 Spectrum ...)
    #       so a long -LoraChain can never overwrite a built-in node
    $loraNode = 100
    foreach ($l in $loraList) {
      $wf["$loraNode"] = @{
        class_type = 'LoraLoaderModelOnly'
        inputs = @{ model = $modelRef; lora_name = $l.name; strength_model = $l.strength }
        _meta = @{ title = ('LoRA ' + $l.name) }
      }
      $modelRef = @("$loraNode", 0)
      $loraNode++
    }
    if ($loraList.Count -gt 0) {
      Write-Host ('lora chain: ' + (($loraList | ForEach-Object { $_.name + '@' + $_.strength }) -join ', ')) -ForegroundColor DarkCyan
    }
  }

  # -- optional flow shift: the official template adds NO ModelSampling node --
  #    (ModelSamplingSD3 shift=5 corrupts MOSS sigma schedule -> pure noise)
  $nextModel = $modelRef
  if ($Shift -gt 0) {
    $wf['15'] = @{
      class_type = 'ModelSamplingSD3'
      inputs = @{ shift = $Shift; model = $modelRef }
      _meta = @{ title = 'Flow sigma shift' }
    }
    $nextModel = @('15', 0)
  }

  # -- negative-branch skip at layer 22 -------------------------------------
  if ($SlgSingleLayer -ge 0) {
    $wf['13'] = @{
      class_type = 'SkipLayerGuidanceDiTSimple'
      inputs = @{ double_layers = ''; single_layers = "$SlgSingleLayer"; start_percent = 0.0; end_percent = 1.0; model = $nextModel }
      _meta = @{ title = 'Uncond skip' }
    }
    $nextModel = @('13', 0)
  }

  $wf['4'] = @{ class_type = 'CLIPTextEncode'; inputs = @{ text = $positiveText; clip = @('11', 0) }; _meta = @{ title = 'positive' } }
  $wf['5'] = @{ class_type = 'CLIPTextEncode'; inputs = @{ text = $Negative; clip = @('11', 0) }; _meta = @{ title = 'negative' } }

  $posRef = @('4', 0)
  $negRef = @('5', 0)

  # -- control mode: pin the composition to the supplied depth / colour map ---
  $useSteps = $Steps; $useCfg = $Cfg; $useSampler = $Sampler; $useSched = $Scheduler
  if ($ctrlMode) {
    # Depth and colour each need their OWN LoadImage: wiring both to node 40 silently feeds
    # the depth map into the colour slot, so -ColorMap has no effect at all.
    $depthRef = $null
    $colorRef = $null
    if ($script:DepthMapName) {
      $wf['40'] = @{ class_type = 'LoadImage'; inputs = @{ image = $script:DepthMapName }; _meta = @{ title = 'depth map' } }
      $depthRef = @('40', 0)
    }
    if ($script:ColorMapName) {
      $colorNode = @{ class_type = 'LoadImage'; inputs = @{ image = $script:ColorMapName }; _meta = @{ title = 'colour map' } }
      if ($script:DepthMapName) {
        $wf['41'] = $colorNode
        $colorRef = @('41', 0)
      } else {
        $wf['40'] = $colorNode
        $colorRef = @('40', 0)
      }
    }
    $ctrlInputs = @{
      positive = $posRef; negative = $negRef; vae = @('12', 0)
      strength = $CtrlStrength; start_percent = 0.0; end_percent = $CtrlEnd
    }
    if ($depthRef) { $ctrlInputs['depth_map'] = $depthRef }
    if ($colorRef) { $ctrlInputs['color_map'] = $colorRef }
    $wf['50'] = @{ class_type = 'MOSSImageControl'; inputs = $ctrlInputs; _meta = @{ title = 'colour/depth control' } }
    $posRef = @('50', 0)
    $negRef = @('50', 1)
    # the control recipe is the standard 25-step one; nudging only the untouched defaults
    if ($Steps -eq 8) { $useSteps = 25 }
    if ($Cfg -eq 1.0) { $useCfg = 2.5 }
    if ($Sampler -eq 'er_sde') { $useSampler = 'euler' }
    if ($Scheduler -eq 'simple') { $useSched = 'normal' }
  }

  # -- tile control: residual branch that pins composition, rebuilds detail -----
  if ($script:TileName) {
    $wf['60'] = @{ class_type = 'MossTileControlLoader'; inputs = @{ name = $TileAdapter }; _meta = @{ title = 'tile adapter' } }
    $wf['62'] = @{ class_type = 'LoadImage'; inputs = @{ image = $script:TileName }; _meta = @{ title = 'tile image' } }
    # the adapter expects the guide at latent resolution; feeding a small guide
    # straight in produces a halftone grid over the whole frame
    $wf['63'] = @{
      class_type = 'ImageScale'
      inputs = @{ image = @('62', 0); upscale_method = 'lanczos'; width = $Width; height = $Height; crop = 'center' }
      _meta = @{ title = 'tile resize' }
    }
    $wf['61'] = @{
      class_type = 'MossTileControlApply'
      inputs = @{
        model = $nextModel; control = @('60', 0); vae = @('12', 0); image = @('63', 0)
        strength = $TileStrength; start_percent = 0.0; end_percent = $TileEnd
      }
      _meta = @{ title = 'tile control' }
    }
    $nextModel = @('61', 0)
  }

  # -- Spectrum: forecast the back half of the schedule instead of running it --
  if (-not $NoSpectrum -and -not $ctrlMode -and $useSteps -ge 20) {
    $wf['25'] = @{
      class_type = 'SpectrumMOSSImageAdaptive'
      inputs = @{
        model = $nextModel
        warmup_steps = $SpectrumWarmup; detail_guard_steps = $SpectrumGuard
        tail_actual_steps = 1; post_guard_horizon_cap = 6
        window_size = 2.0; flex_window = 0.5; cache_device = 'main_device'
        error_tolerance = 1.0; debug = [bool]$SpectrumDebug; warn_unverified_sampler = $true
      }
      _meta = @{ title = 'Spectrum forecast' }
    }
    $nextModel = @('25', 0)
  }

  # -- latent: empty for t2i, VAE-encoded init image for img2img -------------
  if ($script:InitImageName) {
    $wf['30'] = @{ class_type = 'LoadImage'; inputs = @{ image = $script:InitImageName }; _meta = @{ title = 'init image' } }
    $wf['31'] = @{
      class_type = 'ImageScale'
      inputs = @{ image = @('30', 0); upscale_method = 'lanczos'; width = $Width; height = $Height; crop = 'center' }
      _meta = @{ title = 'resize to canvas' }
    }
    $wf['32'] = @{ class_type = 'VAEEncode'; inputs = @{ pixels = @('31', 0); vae = @('12', 0) }; _meta = @{ title = 'VAE encode' } }
    $latentRef = @('32', 0)
    $useDenoise = $Denoise
  } else {
    $wf['6'] = @{ class_type = 'EmptyFlux2LatentImage'; inputs = @{ width = $Width; height = $Height; batch_size = 1 }; _meta = @{ title = 'empty latent' } }
    $latentRef = @('6', 0)
    $useDenoise = 1.0
  }

  $wf['16'] = @{
    class_type = 'KSampler'
    inputs = @{
      seed = $UseSeed; steps = $useSteps; cfg = $useCfg
      sampler_name = $useSampler; scheduler = $useSched; denoise = $useDenoise
      model = $nextModel; positive = $posRef; negative = $negRef; latent_image = $latentRef
    }
    _meta = @{ title = 'KSampler' }
  }

  $wf['17'] = @{ class_type = 'VAEDecode'; inputs = @{ samples = @('16', 0); vae = @('12', 0) }; _meta = @{ title = 'VAE Decode' } }
  $wf['18'] = @{ class_type = 'SaveImage'; inputs = @{ filename_prefix = 'moss'; images = @('17', 0) }; _meta = @{ title = 'Save Image' } }

  return $wf
}

function Build-EditWorkflow {
  param([int64]$UseSeed)

  $wf = [ordered]@{}

  $wf['10'] = @{ class_type = 'UNETLoader'; inputs = @{ unet_name = $Unet; weight_dtype = 'default' }; _meta = @{ title = 'MOSS DiT' } }
  $wf['11'] = @{ class_type = 'CLIPLoader'; inputs = @{ clip_name = $ClipName; type = 'moss_image'; device = 'default' }; _meta = @{ title = 'MOSS TE (Qwen3.5-9B)' } }
  $wf['12'] = @{ class_type = 'VAELoader';  inputs = @{ vae_name = $VaeName }; _meta = @{ title = 'MOSS VAE' } }

  # the edit LoRA replaces the DMD distillation LoRA: they are not meant to stack
  $wf['22'] = @{
    class_type = 'LoraLoaderModelOnly'
    inputs = @{ model = @('10', 0); lora_name = $EditLora; strength_model = $EditStrength }
    _meta = @{ title = 'MOSS edit LoRA' }
  }
  $nextModel = @('22', 0)

  if ($SlgSingleLayer -ge 0) {
    $wf['13'] = @{
      class_type = 'SkipLayerGuidanceDiTSimple'
      inputs = @{ double_layers = ''; single_layers = "$SlgSingleLayer"; start_percent = 0.0; end_percent = 1.0; model = $nextModel }
      _meta = @{ title = 'Uncond skip' }
    }
    $nextModel = @('13', 0)
  }

  # -- tile control (optional): same residual branch as the t2i path ----------
  if ($script:TileName) {
    $wf['60'] = @{ class_type = 'MossTileControlLoader'; inputs = @{ name = $TileAdapter }; _meta = @{ title = 'tile adapter' } }
    $wf['62'] = @{ class_type = 'LoadImage'; inputs = @{ image = $script:TileName }; _meta = @{ title = 'tile image' } }
    # the adapter expects the guide at latent resolution; feeding a small guide
    # straight in produces a halftone grid over the whole frame
    $wf['63'] = @{
      class_type = 'ImageScale'
      inputs = @{ image = @('62', 0); upscale_method = 'lanczos'; width = $Width; height = $Height; crop = 'center' }
      _meta = @{ title = 'tile resize' }
    }
    $wf['61'] = @{
      class_type = 'MossTileControlApply'
      inputs = @{
        model = $nextModel; control = @('60', 0); vae = @('12', 0); image = @('63', 0)
        strength = $TileStrength; start_percent = 0.0; end_percent = $TileEnd
      }
      _meta = @{ title = 'tile control' }
    }
    $nextModel = @('61', 0)
  }

  # -- references: the picture to edit + any extra angles of the same subject --
  $wf['30'] = @{ class_type = 'LoadImage'; inputs = @{ image = $script:InitImageName }; _meta = @{ title = 'source image' } }

  # edit defaults follow the official template: 50 steps, CFG 3.0, euler/normal
  $eSteps = if ($Steps -ne 8) { $Steps } else { 50 }
  $eCfg = if ($Cfg -ne 1.0) { $Cfg } else { 3.0 }
  $eSampler = if ($Sampler -ne 'er_sde') { $Sampler } else { 'euler' }
  $eSched = if ($Scheduler -ne 'simple') { $Scheduler } else { 'normal' }

  # the autogrow image input lands as a dotted key: "images.image_0"
  $teInputs = [ordered]@{
    clip = @('11', 0)
    prompt = $Prompt
    edit_format = $EditFormat
    vae = @('12', 0)
    image_strength = $EditImageStrength
    'images.image_0' = @('30', 0)
  }
  # extra angles land as image_1 .. image_9 (the node caps at 10 total)
  $refSlot = 1
  foreach ($refName in $script:ExtraRefNames) {
    if ($refSlot -ge 10) { break }
    $refNode = "$(30 + $refSlot)"
    $wf[$refNode] = @{ class_type = 'LoadImage'; inputs = @{ image = $refName }; _meta = @{ title = "reference $refSlot" } }
    $teInputs["images.image_$refSlot"] = @($refNode, 0)
    $refSlot++
  }
  $wf['20'] = @{
    class_type = 'TextEncodeMOSSImageEdit'
    inputs = $teInputs
    _meta = @{ title = 'edit instruction + references' }
  }
  $wf['21'] = @{ class_type = 'CLIPTextEncode'; inputs = @{ clip = @('11', 0); text = $Negative }; _meta = @{ title = 'negative' } }
  $wf['6'] = @{ class_type = 'EmptyFlux2LatentImage'; inputs = @{ width = $Width; height = $Height; batch_size = 1 }; _meta = @{ title = 'empty latent' } }

  $wf['16'] = @{
    class_type = 'KSampler'
    inputs = @{
      seed = $UseSeed; steps = $eSteps; cfg = $eCfg
      sampler_name = $eSampler; scheduler = $eSched; denoise = 1.0
      model = $nextModel; positive = @('20', 0); negative = @('21', 0); latent_image = @('6', 0)
    }
    _meta = @{ title = 'KSampler' }
  }
  $wf['17'] = @{ class_type = 'VAEDecode'; inputs = @{ samples = @('16', 0); vae = @('12', 0) }; _meta = @{ title = 'VAE Decode' } }
  $wf['18'] = @{ class_type = 'SaveImage'; inputs = @{ filename_prefix = 'moss'; images = @('17', 0) }; _meta = @{ title = 'Save Image' } }

  return $wf
}

function Invoke-ComfyRun {
  param($wf, [int64]$UseSeed, [string]$Label = '')

  $ks = $wf['16'].inputs
  $payload = @{ prompt = $wf; client_id = [guid]::NewGuid().ToString() } | ConvertTo-Json -Depth 20 -Compress
  Write-Host ("submitting{0}: {1}x{2} steps={3} cfg={4} seed={5}" -f `
    $(if ($Label) { " [$Label]" } else { '' }), $Width, $Height, $ks.steps, $ks.cfg, $UseSeed) -ForegroundColor Cyan

  # PowerShell 5.1 encodes a string body as ISO-8859-1, which turns every
  # non-ASCII char into '?'. Send raw UTF-8 bytes so Chinese prompts survive.
  $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
  $resp = Invoke-RestMethod -Uri "$BaseUrl/prompt" -Method Post -Body $bodyBytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 60
  $pid2 = $resp.prompt_id
  if (-not $pid2) { throw "submit failed: $($resp | ConvertTo-Json -Depth 6)" }
  "queued prompt_id=$pid2" | Write-Host

  $sw = [Diagnostics.Stopwatch]::StartNew()
  $lastTick = -1
  $hist = $null
  while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
    try { $hist = Invoke-RestMethod -Uri "$BaseUrl/history/$pid2" -TimeoutSec 10 } catch { $hist = $null }
    if ($hist -and $hist.PSObject.Properties.Name -contains $pid2) { break }
    $t = [int][Math]::Floor($sw.Elapsed.TotalSeconds)
    if ($t -ne $lastTick -and ($t % 5) -eq 0) {
      Write-Host ("  ... {0}s" -f $t)
      $lastTick = $t
    }
    Start-Sleep -Milliseconds 800
  }
  if (-not $hist -or -not ($hist.PSObject.Properties.Name -contains $pid2)) {
    throw "timed out after $TimeoutSec s (prompt_id=$pid2)"
  }

  $entry = $hist.$pid2
  if ($entry.status.status_str -ne 'success') {
    throw "generation failed: $($entry.status | ConvertTo-Json -Depth 8)"
  }

  $images = @()
  foreach ($nodeId in $entry.outputs.PSObject.Properties.Name) {
    foreach ($img in $entry.outputs.$nodeId.images) { $images += $img }
  }
  if (-not $images) { throw 'no images in history output' }

  $comfyOut = Join-Path $ComfyRoot 'output'
  $saved = @()
  foreach ($img in $images) {
    $src = Join-Path $comfyOut $img.filename
    if (-not (Test-Path $src)) { $src = Join-Path (Join-Path $comfyOut $img.subfolder) $img.filename }
    if (-not (Test-Path $src)) { Write-Host "WARN missing $src"; continue }
    $dst = Get-FreeFile -dir $OutDir -summary $Summary
    Copy-Item $src $dst -Force
    $saved += $dst
  }

  # QC must run before the saved paths are printed: the Node wrapper settles as
  # soon as it sees @@SAVED@@ and kills the shell after a short grace period, so
  # anything printed after the path line would be truncated.
  if ($Qc -and $saved.Count -gt 0) { Invoke-DeskQc -Files $saved }

  "elapsed {0:N1}s" -f $sw.Elapsed.TotalSeconds | Write-Host
  "seed=$UseSeed" | Write-Host
  foreach ($s in $saved) {
    Write-Host $s -ForegroundColor Green
    # PowerShell 5.1 writes non-ASCII stdout as GBK even when redirected to a
    # pipe, which corrupts Chinese file names for the Node caller. Emit a
    # Base64 copy so the plugin can recover the exact path regardless of code page.
    Write-Host ('@@SAVED@@ ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$s)))
  }
  return $saved
}

# --------------------------- optional QC hook --------------------------------
# Opt-in post-check: ask an external vision CLI about each saved image.
# This script ships no QC engine of its own — point DESK_CLI at any CLI that
# accepts:  qc --image <file> --samples N --min-hits N --hard true|false
# The hook only prints; a failed check never turns a good generation into an
# error.
$script:DeskNode = if ($env:NODE_EXE) { $env:NODE_EXE } else { (Get-Command node -ErrorAction SilentlyContinue).Source }
$script:DeskCli  = if ($env:DESK_CLI) { $env:DESK_CLI } else { '' }

# Optional review-hook, looked up next to this script only.
$script:DeskReview = @(
  (Join-Path $PSScriptRoot 'review.ps1')
) | Where-Object { Test-Path $_ } | Select-Object -First 1

function Invoke-DeskQc {
  param([string[]]$Files)

  if (-not $script:DeskCli -or -not (Test-Path $script:DeskCli)) {
    Write-Host 'QC skipped: set DESK_CLI to a QC CLI (qc --image <file> --samples N --min-hits N --hard true)' -ForegroundColor Yellow
    return
  }
  $node = $script:DeskNode
  if (-not (Test-Path $node)) { $node = 'node' }

  foreach ($f in $Files) {
    $cliArgs = @($script:DeskCli, 'qc', '--image', $f,
      '--samples', "$QcSamples", '--min-hits', "$QcMinHits",
      '--hard', $(if ($QcAll) { 'false' } else { 'true' }))
    if ($QcFocus) { $cliArgs += @('--focus', $QcFocus) }

    Write-Host ''
    Write-Host ('--- QC - {0} ---' -f (Split-Path -Leaf $f)) -ForegroundColor DarkCyan
    $raw = ''
    try { $raw = (& $node @cliArgs 2>&1 | Out-String) }
    catch { Write-Host "QC error: $($_.Exception.Message)" -ForegroundColor Yellow; continue }

    # human-readable lines pass through; @@DESK@@ lines are machine-only
    $verdict = ''
    $reason = ''
    foreach ($line in ($raw -split "`r?`n")) {
      if ($line -like '@@DESK@@ *') {
        try {
          $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($line.Substring(10).Trim())) | ConvertFrom-Json
          $verdict = $json.verdict
          if ($json.confirmed) { $reason = ($json.confirmed | ForEach-Object { "$($_.tag)/$($_.part)" }) -join ', ' }
        } catch { }
        continue
      }
      if ($line.Trim()) { Write-Host $line }
    }

    if ($verdict -eq 'fail') {
      Write-Host '-> rejected: fix before delivery (locate the defect, build a mask, rerun with moss-inpaint.ps1)' -ForegroundColor Red
      if ($QcReview -and (Test-Path $script:DeskReview)) {
        try {
          & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:DeskReview `
            -Path $f -Reason ("auto-rejected: " + $(if ($reason) { $reason } else { 'hard signal' })) `
            -Next 'locate the defect, build a mask, rerun the masked region with moss-inpaint.ps1, or roll a new seed' `
            -Summary $Summary -Verdict reject 2>&1 | Out-Null
        } catch { Write-Host "review push skipped: $($_.Exception.Message)" -ForegroundColor DarkYellow }
      }
    } elseif ($verdict -eq 'pass') {
      Write-Host '-> passed' -ForegroundColor Green
    }
  }
}

function Do-Gen {
  # -Layout carries its own caption, so -Prompt is only needed without it
  if (-not $Prompt -and -not $Layout) { throw '-Prompt (or -Layout) is required for -Action gen' }
  if (-not $ComfyRoot) { throw 'ComfyUI install dir not found. Set COMFY_ROOT to the folder containing main.py.' }

  if (-not (Test-Port $ComfyPort)) {
    if ($NoStart) { throw "ComfyUI is not running on :$ComfyPort and -NoStart was given." }
    Do-Start
    if (-not (Test-Port $ComfyPort)) { throw 'ComfyUI failed to start.' }
  }

  if ($Seed -lt 0) { $useSeed = [int64](Get-Random -Minimum 0 -Maximum 2147483647) } else { $useSeed = $Seed }

  # imgs2img: ComfyUI can only read from its own input dir, so stage a copy there
  $script:InitImageName = ''
  if ($InitImage) {
    $src = (Resolve-Path -LiteralPath $InitImage).Path
    $inDir = Join-Path $ComfyRoot 'input'
    if (-not (Test-Path $inDir)) { New-Item -ItemType Directory -Path $inDir -Force | Out-Null }
    $script:InitImageName = 'mossinit_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($src)
    Copy-Item -LiteralPath $src -Destination (Join-Path $inDir $script:InitImageName) -Force
    Write-Host ("init image: {0} -> input\{1}" -f (Split-Path -Leaf $src), $script:InitImageName) -ForegroundColor DarkGray
  }

  # control maps must live in ComfyUI's input dir as well
  $script:DepthMapName = ''
  if ($DepthMap) {
    $src = (Resolve-Path -LiteralPath $DepthMap).Path
    $inDir = Join-Path $ComfyRoot 'input'
    if (-not (Test-Path $inDir)) { New-Item -ItemType Directory -Path $inDir -Force | Out-Null }
    $script:DepthMapName = 'mossdepth_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($src)
    Copy-Item -LiteralPath $src -Destination (Join-Path $inDir $script:DepthMapName) -Force
    Write-Host ("depth map: {0} -> input\{1}" -f (Split-Path -Leaf $src), $script:DepthMapName) -ForegroundColor DarkGray
  }
  $script:ColorMapName = ''
  if ($ColorMap) {
    $src = (Resolve-Path -LiteralPath $ColorMap).Path
    $inDir = Join-Path $ComfyRoot 'input'
    if (-not (Test-Path $inDir)) { New-Item -ItemType Directory -Path $inDir -Force | Out-Null }
    $script:ColorMapName = 'mosscolor_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($src)
    Copy-Item -LiteralPath $src -Destination (Join-Path $inDir $script:ColorMapName) -Force
    Write-Host ("colour map: {0} -> input\{1}" -f (Split-Path -Leaf $src), $script:ColorMapName) -ForegroundColor DarkGray
  }

  $script:ExtraRefNames = @()
  $script:TileName = ''
  if ($Tile) {
    $src = (Resolve-Path -LiteralPath $Tile).Path
    $inDir = Join-Path $ComfyRoot 'input'
    if (-not (Test-Path $inDir)) { New-Item -ItemType Directory -Path $inDir -Force | Out-Null }
    $script:TileName = 'mosstile_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($src)
    Copy-Item -LiteralPath $src -Destination (Join-Path $inDir $script:TileName) -Force
    Write-Host ("tile image: {0} -> input\{1}" -f (Split-Path -Leaf $src), $script:TileName) -ForegroundColor DarkGray
  }

  $wf = Build-Workflow -UseSeed $useSeed
  $loraLabel = if ($NoLora) { 'off' } elseif ($DepthMap -or $ColorMap) { 'off (control adapter only)' } elseif ($Tile) { 'off (tile control only)' } else { $LoraName }
  Write-Host ("lora: $loraLabel") -ForegroundColor DarkGray
  return Invoke-ComfyRun -wf $wf -UseSeed $useSeed -Label 'gen'
}

function Do-Edit {
  if (-not $Prompt) { throw '-Prompt is required for -Action edit (write the instruction)' }
  if (-not $InitImage) { throw '-InitImage is required for -Action edit (the picture to change)' }
  if (-not $ComfyRoot) { throw 'ComfyUI install dir not found. Set COMFY_ROOT to the folder containing main.py.' }

  if (-not (Test-Port $ComfyPort)) {
    if ($NoStart) { throw "ComfyUI is not running on :$ComfyPort and -NoStart was given." }
    Do-Start
    if (-not (Test-Port $ComfyPort)) { throw 'ComfyUI failed to start.' }
  }

  $loraPath = Join-Path (Join-Path $ComfyRoot 'models\loras') $EditLora
  if (-not (Test-Path $loraPath)) { throw "edit LoRA not found: $loraPath" }

  if ($Seed -lt 0) { $useSeed = [int64](Get-Random -Minimum 0 -Maximum 2147483647) } else { $useSeed = $Seed }

  # the reference must live in ComfyUI's own input dir
  $src = (Resolve-Path -LiteralPath $InitImage).Path
  $inDir = Join-Path $ComfyRoot 'input'
  if (-not (Test-Path $inDir)) { New-Item -ItemType Directory -Path $inDir -Force | Out-Null }
  $script:InitImageName = 'mossedit_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($src)
  Copy-Item -LiteralPath $src -Destination (Join-Path $inDir $script:InitImageName) -Force
  Write-Host ("source: {0} -> input\{1}" -f (Split-Path -Leaf $src), $script:InitImageName) -ForegroundColor DarkGray

  # extra angles of the same subject: staged in order, wired as images.image_1..
  $script:ExtraRefNames = @()
  # accept a real array (pwsh call) and a single comma-joined token (node spawn)
  $refList = @()
  foreach ($e in $ExtraRef) { if ($e) { $refList += ($e -split ',') } }
  foreach ($extra in $refList) {
    if (-not $extra) { continue }
    $esrc = (Resolve-Path -LiteralPath $extra).Path
    $ename = 'mossref_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($esrc)
    Copy-Item -LiteralPath $esrc -Destination (Join-Path $inDir $ename) -Force
    $script:ExtraRefNames += $ename
    Write-Host ("reference: {0} -> input\{1}" -f (Split-Path -Leaf $esrc), $ename) -ForegroundColor DarkGray
  }

  $script:TileName = ''
  if ($Tile) {
    $tsrc = (Resolve-Path -LiteralPath $Tile).Path
    $script:TileName = 'mosstile_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($tsrc)
    Copy-Item -LiteralPath $tsrc -Destination (Join-Path $inDir $script:TileName) -Force
    Write-Host ("tile image: {0} -> input\{1}" -f (Split-Path -Leaf $tsrc), $script:TileName) -ForegroundColor DarkGray
  }

  $wf = Build-EditWorkflow -UseSeed $useSeed
  Write-Host ("edit lora: {0}  format={1}  strength={2}" -f $EditLora, $EditFormat, $EditStrength) -ForegroundColor DarkGray
  return Invoke-ComfyRun -wf $wf -UseSeed $useSeed -Label 'edit'
}

function Do-Probe {
  if (-not (Test-Port $ComfyPort)) { throw "ComfyUI not running on :$ComfyPort" }
  $oi = Invoke-RestMethod -Uri "$BaseUrl/object_info" -TimeoutSec 60
  $names = @('UNETLoader', 'CLIPLoader', 'VAELoader', 'LoraLoaderModelOnly', 'ModelSamplingSD3',
             'SkipLayerGuidanceDiTSimple', 'EmptyFlux2LatentImage', 'KSampler', 'VAEDecode', 'SaveImage')
  foreach ($n in $names) {
    if ($oi.PSObject.Properties.Name -contains $n) {
      "OK   {0}" -f $n | Write-Host -ForegroundColor Green
    } else {
      "MISS {0}" -f $n | Write-Host -ForegroundColor Red
    }
  }
  Write-Host ''
  'clip types containing moss:' | Write-Host
  ($oi.CLIPLoader.input.required.type[0] | Where-Object { $_ -like '*moss*' })
  'unet list:' | Write-Host
  ($oi.UNETLoader.input.required.unet_name[0] | Select-Object -First 20)
  'clip list:' | Write-Host
  ($oi.CLIPLoader.input.required.clip_name[0] | Select-Object -First 20)
  'vae list:' | Write-Host
  ($oi.VAELoader.input.required.vae_name[0] | Select-Object -First 20)
  'lora list:' | Write-Host
  ($oi.LoraLoaderModelOnly.input.required.lora_name[0] | Select-Object -First 40)
}

# ------------------------------- dispatch -----------------------------------
switch ($Action) {
  'status' { Do-Status }
  'models' { Show-Models }
  'start'  { Do-Start }
  'stop'   { Do-Stop }
  'probe'  { Do-Probe }
  'gen'    { Do-Gen | Out-Null }
  'edit'   { Do-Edit | Out-Null }
}
