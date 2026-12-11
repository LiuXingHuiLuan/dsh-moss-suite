<#
.SYNOPSIS
  Masked latent repaint (SetLatentNoiseMask): only the masked area is
  resampled, everything outside stays pixel-identical.
.DESCRIPTION
  For "remove one object / repaint one region" work. Different from -Action
  edit (which follows the instruction but cannot erase a whole block) and from
  plain img2img (low denoise cannot remove things, high denoise redraws the
  whole frame): outside the mask the original latent is not denoised at all,
  inside the mask denoise runs at 1.0.
.EXAMPLE
  .\moss-inpaint.ps1 -InitImage ref\photo.png -Mask ref\mask.png `
      -Prompt "a plain wooden door, even daylight." -Summary masked-repaint
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$InitImage,
  [Parameter(Mandatory = $true)][string]$Mask,
  [Parameter(Mandatory = $true)][string]$Prompt,
  [string]$Summary = '掩码重绘',
  [string]$Negative = 'worst quality, bad anatomy, extra limbs, deformed hands, watermark, jpeg artifact',
  [int]$Width = 0,
  [int]$Height = 0,
  [int]$Steps = 25,
  [double]$Cfg = 2.5,
  [string]$Sampler = 'euler',
  [string]$Scheduler = 'normal',
  [int]$Seed = -1,
  [double]$Denoise = 1.0,
  [int]$SlgSingleLayer = 22,
  [string]$LoraName = '',
  [double]$LoraStrength = 1.0,
  [string]$OutDir = 'MOSS-Picture',
  [string]$Server = 'http://127.0.0.1:8188',
  [int]$TimeoutSec = 1200,
  [switch]$NoStart
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$ComfyRoot = $env:COMFY_ROOT
if (-not $ComfyRoot) { throw 'Set COMFY_ROOT to your ComfyUI install directory (the folder containing main.py).' }
$comfyIn = Join-Path $ComfyRoot 'input'
$comfyOut = Join-Path $ComfyRoot 'output'

function Resolve-Input([string]$p) {
  if (-not [IO.Path]::IsPathRooted($p)) { $p = Join-Path $root $p }
  if (-not (Test-Path -LiteralPath $p)) { throw "找不到文件: $p" }
  (Resolve-Path -LiteralPath $p).Path
}

$initPath = Resolve-Input $InitImage
$maskPath = Resolve-Input $Mask

if (-not $NoStart) {
  try { Invoke-RestMethod "$Server/system_stats" -TimeoutSec 3 | Out-Null }
  catch {
    Write-Host 'ComfyUI 未运行，正在启动…'
    & (Join-Path $root 'moss-gen.ps1') -Action start | Out-Null
    $deadline = (Get-Date).AddMinutes(6)
    $ready = $false
    while (-not $ready -and (Get-Date) -lt $deadline) {
      Start-Sleep -Seconds 3
      try { Invoke-RestMethod "$Server/system_stats" -TimeoutSec 3 | Out-Null; $ready = $true } catch { }
    }
  }
}

# --- 尺寸：缺省跟随原图（用 Pillow 读，GDI+ 不认 webp） ---
$py = if ($env:COMFY_PY) { $env:COMFY_PY }
      elseif (Test-Path (Join-Path $ComfyRoot 'venv\Scripts\python.exe')) { Join-Path $ComfyRoot 'venv\Scripts\python.exe' }
      else { 'python' }
$dim = & $py -c "from PIL import Image;im=Image.open(r'$initPath');print(im.size[0],im.size[1])"
$parts = "$dim".Trim().Split(' ')
$sw = [int]$parts[0]; $sh = [int]$parts[1]
if ($Width -le 0) { $Width = [int]([math]::Round($sw / 16.0) * 16) }
if ($Height -le 0) { $Height = [int]([math]::Round($sh / 16.0) * 16) }

# --- 输入文件进 ComfyUI input ---
$initName = 'inpaint_src_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($initPath)
$maskName = 'inpaint_mask_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + [IO.Path]::GetExtension($maskPath)
Copy-Item -LiteralPath $initPath -Destination (Join-Path $comfyIn $initName) -Force
Copy-Item -LiteralPath $maskPath -Destination (Join-Path $comfyIn $maskName) -Force

$seed = if ($Seed -ge 0) { $Seed } else { Get-Random -Minimum 1 -Maximum 2147483000 }
$prefix = 'mossinpaint_' + [guid]::NewGuid().ToString('N').Substring(0, 8)

$wf = [ordered]@{
  '10' = @{ class_type = 'UNETLoader';  inputs = @{ unet_name = 'moss_image_sft_nvfp4.safetensors'; weight_dtype = 'default' } }
  '11' = @{ class_type = 'CLIPLoader';  inputs = @{ clip_name = 'qwen3.5_9b_w4a8_gptq.safetensors'; type = 'moss_image'; device = 'default' } }
  '12' = @{ class_type = 'VAELoader';   inputs = @{ vae_name = 'flux2-vae_small.safetensors' } }
  '4'  = @{ class_type = 'CLIPTextEncode'; inputs = @{ text = $Prompt; clip = @('11', 0) } }
  '5'  = @{ class_type = 'CLIPTextEncode'; inputs = @{ text = $Negative; clip = @('11', 0) } }
  '30' = @{ class_type = 'LoadImage'; inputs = @{ image = $initName; upload = 'image' } }
  '31' = @{ class_type = 'ImageScale'; inputs = @{ image = @('30', 0); upscale_method = 'lanczos'; width = $Width; height = $Height; crop = 'center' } }
  '32' = @{ class_type = 'VAEEncode'; inputs = @{ pixels = @('31', 0); vae = @('12', 0) } }
  '40' = @{ class_type = 'LoadImage'; inputs = @{ image = $maskName; upload = 'image' } }
  '41' = @{ class_type = 'ImageToMask'; inputs = @{ image = @('40', 0); channel = 'red' } }
  '42' = @{ class_type = 'SetLatentNoiseMask'; inputs = @{ samples = @('32', 0); mask = @('41', 0) } }
}

$modelRef = @('10', 0)
if ($LoraName) {
  $wf['20'] = @{ class_type = 'LoraLoaderModelOnly'; inputs = @{ lora_name = $LoraName; strength_model = $LoraStrength; model = @('10', 0) } }
  $modelRef = @('20', 0)
}
if ($SlgSingleLayer -ge 0) {
  $wf['13'] = @{ class_type = 'SkipLayerGuidanceDiTSimple'; inputs = @{ double_layers = ''; single_layers = "$SlgSingleLayer"; start_percent = 0.0; end_percent = 1.0; model = $modelRef } }
  $modelRef = @('13', 0)
}

$wf['16'] = @{ class_type = 'KSampler'; inputs = @{
    seed = $seed; steps = $Steps; cfg = $Cfg; sampler_name = $Sampler; scheduler = $Scheduler; denoise = $Denoise
    model = $modelRef; positive = @('4', 0); negative = @('5', 0); latent_image = @('42', 0) } }
$wf['17'] = @{ class_type = 'VAEDecode'; inputs = @{ samples = @('16', 0); vae = @('12', 0) } }
$wf['18'] = @{ class_type = 'SaveImage'; inputs = @{ filename_prefix = $prefix; images = @('17', 0) } }

$payload = @{ prompt = $wf; client_id = 'dsh-inpaint' } | ConvertTo-Json -Depth 30 -Compress
$bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
$res = Invoke-RestMethod -Uri "$Server/prompt" -Method Post -Body $bytes -ContentType 'application/json'
$pid_ = $res.prompt_id
Write-Host "已提交 $pid_ ($Width x $Height, $Steps 步, CFG $Cfg, seed $seed)"

$deadline = (Get-Date).AddSeconds($TimeoutSec)
$file = $null
while (-not $file -and (Get-Date) -lt $deadline) {
  Start-Sleep -Seconds 4
  $file = Get-ChildItem $comfyOut -Filter "$prefix*" -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $file) {
    $q = $null
    try { $q = Invoke-RestMethod "$Server/queue" -TimeoutSec 5 } catch { }
    if ($q -and $q.queue_running.Count -eq 0 -and $q.queue_pending.Count -eq 0) {
      Start-Sleep -Seconds 3
      $file = Get-ChildItem $comfyOut -Filter "$prefix*" -ErrorAction SilentlyContinue | Select-Object -First 1
      if (-not $file) { throw '任务已从队列消失但没有产物 —— 去看 ComfyUI 控制台报错' }
    }
  }
}
if (-not $file) { throw "超时 ${TimeoutSec}s 仍无输出" }

if (-not [IO.Path]::IsPathRooted($OutDir)) { $OutDir = Join-Path $root $OutDir }
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir | Out-Null }
$i = 1
$target = Join-Path $OutDir ("{0}_{1:d3}.png" -f $Summary, $i)
while (Test-Path $target) { $i++; $target = Join-Path $OutDir ("{0}_{1:d3}.png" -f $Summary, $i) }
Copy-Item -LiteralPath $file.FullName -Destination $target -Force
Write-Host "saved $target"
$target
