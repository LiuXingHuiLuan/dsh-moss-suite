/**
 * dsh-moss-suite — exposes MOSS-Image generation on a local ComfyUI as tools.
 *
 * The ComfyUI workflow graph lives in ONE place: `scripts/moss-gen.ps1`.
 * This package is deliberately a wrapper, not a second implementation — two
 * graphs (JS / PowerShell) drift apart the first time a parameter changes.
 * Here we only do packaging: argument validation, background jobs with a live
 * progress bar, and collecting the saved PNG paths.
 *
 * Tools:
 *   moss_status   server state + VRAM + installed weights (inline, instant)
 *   moss_models   list available unet / clip / vae / lora / adapter files
 *   moss_gen      text-to-image (background job with a progress bar)
 *   moss_edit     reference-image editing (instruction-driven, rest of the
 *                 frame preserved)
 *   moss_stop     stop ComfyUI and hand the VRAM back
 *
 * Parameter semantics, tier table, layout JSON and the edit vs img2img split
 * are documented in README.md and docs/parameters.md.
 *
 * @module dsh-moss-suite
 */

import fs from 'node:fs'
import path from 'node:path'

import { collectPngPaths, runPwsh, tailLines } from './lib/ps.js'

export const name = 'moss-suite'

/** 生图本身走 jobs（要进度条），状态查询不需要 */
export const inject = ['tools', 'jobs']

const DEFAULTS = {
  /** 工作区根目录；留空 = 当前会话 cwd */
  workspaceDir: '',
  /** moss-gen.ps1 的绝对路径；留空 = <workspaceDir>/moss-gen.ps1 */
  scriptPath: '',
  /** 出图目录（相对工作区）；.ps1 自己也有一层默认值，这里只是兜底 */
  outputDir: 'MOSS-Picture',
  /** 单次生成的时间预算（秒），透传给 -TimeoutSec */
  timeoutSec: 1200,
  /** 总开关 */
  enabled: true,
}

let cfg = { ...DEFAULTS }
let state = { logger: null }

function log(...args) {
  if (state.logger && typeof state.logger.info === 'function') state.logger.info(...args)
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

function sessionCwd(exec) {
  const cwd = exec?.agent?.session?.header?.cwd
  return typeof cwd === 'string' && cwd !== '' ? cwd : process.cwd()
}

function workspaceOf(exec) {
  return path.resolve(cfg.workspaceDir || sessionCwd(exec))
}

function scriptOf(exec) {
  const explicit = String(cfg.scriptPath || '').trim()
  if (explicit !== '') return path.resolve(explicit)
  const ws = workspaceOf(exec)
  const flat = path.join(ws, 'moss-gen.ps1')
  if (fs.existsSync(flat)) return flat
  // a plain clone of this repo keeps the scripts in ./scripts
  const nested = path.join(ws, 'scripts', 'moss-gen.ps1')
  if (fs.existsSync(nested)) return nested
  return flat
}

function ownerId(exec) {
  const id = exec?.agent?.id
  return typeof id === 'string' && id !== '' ? id : undefined
}

function clampInt(value, fallback, min, max) {
  const n = Math.round(Number(value))
  if (!Number.isFinite(n)) return fallback
  return Math.max(min, Math.min(max, n))
}

function align16(value, fallback) {
  const n = Math.round(Number(value))
  if (!Number.isFinite(n) || n <= 0) return fallback
  return Math.max(256, Math.min(3072, Math.round(n / 16) * 16))
}

/** 3-15 characters, used as the file-name prefix */
function normalizeSummary(raw, fallback) {
  let s = String(raw ?? '').replace(/[\\/:*?"<>|\r\n\t]/g, '').trim()
  if (s === '') s = String(fallback || 'MOSS出图')
  // 文件名安全：按字符（而非字节）截断
  const chars = [...s]
  if (chars.length > 15) s = chars.slice(0, 15).join('')
  return s
}

/**
 * Build a PowerShell argument vector. Booleans become bare switches (only when
 * true), everything else becomes `-Name value`.
 */
function pushArg(args, name, value) {
  if (value === undefined || value === null) return
  if (typeof value === 'boolean') {
    if (value) args.push(`-${name}`)
    return
  }
  const s = String(value)
  if (s === '') return
  args.push(`-${name}`, s)
}

/**
 * Same, but for a PowerShell string array: `-ExtraRef a.png,b.png`. PowerShell
 * parses the comma-joined token as an array, which is how -ExtraRef is bound.
 */
function pushListArg(args, name, value) {
  if (!Array.isArray(value)) {
    pushArg(args, name, value)
    return
  }
  const items = value.map((v) => String(v ?? '').trim()).filter((v) => v !== '')
  if (items.length === 0) return
  args.push(`-${name}`, items.join(','))
}

const textOutput = {
  schema: {
    type: 'object',
    additionalProperties: false,
    properties: { text: { type: 'string' } },
  },
  render: (_args, value) => [{ type: 'text', text: String(value?.text ?? '') }],
}

const noParams = { type: 'object', additionalProperties: false, properties: {} }

/** Run a short, blocking .ps1 action (status / models / stop). */
async function runShort(exec, action, extraArgs = [], timeoutMs = 120000) {
  const script = scriptOf(exec)
  if (!fs.existsSync(script)) {
    return { ok: false, text: `找不到脚本：${script}\n（配置项 scriptPath / workspaceDir 可覆盖）` }
  }
  try {
    const res = await runPwsh(script, ['-Action', action, ...extraArgs], {
      cwd: workspaceOf(exec),
      timeoutMs,
      // `stop` kills the ComfyUI process the same script may have launched; the
      // pipe can outlive the shell, so settle on the terminal line.
      settleOn: /^(ComfyUI READY\.|stopped|no ComfyUI|port \d+: down)/i,
    })
    const body = (res.stdout || '').trim()
    const err = (res.stderr || '').trim()
    if (res.code !== 0 && !res.settled) {
      return {
        ok: false,
        text: [
          `moss-gen.ps1 -Action ${action} 退出码 ${res.code}`,
          body ? `--- stdout ---\n${body}` : '',
          err ? `--- stderr ---\n${err}` : '',
        ].filter(Boolean).join('\n'),
      }
    }
    return { ok: true, text: body || '(无输出)' }
  } catch (e) {
    return { ok: false, text: `调用失败：${e?.message || String(e)}` }
  }
}

/**
 * Run a generation as a harness background job so the UI shows a live bar.
 * Falls back to blocking execution when the composition has no job service.
 */
async function runGeneration(exec, params) {
  const script = scriptOf(exec)
  if (!fs.existsSync(script)) {
    return {
      text: `找不到脚本：${script}\n（配置项 scriptPath / workspaceDir 可覆盖）`,
    }
  }

  const workspace = workspaceOf(exec)
  const label = `${params.action} ${params.width}x${params.height} · ${params.steps} step · ${params.summary}`
  const jobs = state.jobs
  const owner = ownerId(exec)

  const execute = async (handle) => {
    const started = Date.now()
    let lastLog = ''
    let beat = null
    const tick = () => {
      if (!handle) return
      const s = Math.round((Date.now() - started) / 1000)
      const tail = lastLog ? ` · ${lastLog}` : ''
      try {
        handle.updateProgress(`MOSS ${params.action} · ${s}s${tail}`)
      } catch {
        /* ignore */
      }
    }
    if (handle) {
      tick()
      beat = setInterval(tick, 500)
      beat.unref?.()
    }

    try {
      const res = await runPwsh(script, params.args, {
        cwd: workspace,
        timeoutMs: (params.timeoutSec + 120) * 1000,
        // The saved .png line is the last thing the script prints. When it
        // launched ComfyUI, the server holds the stdout pipe and `close` never
        // fires — settle shortly after the path appears.
        settleOn: /\.png\s*$/i,
        onLine(line) {
          const t = line.trim()
          // 只把「像进度/阶段」的行放进进度条，避免刷屏
          if (/^\s*(\[|step|Step|Seed|seed|保存|Save|duration|耗时|lora|Lora|control|Control|edit|Edit)/.test(t)) {
            lastLog = t.length > 90 ? `${t.slice(0, 90)}…` : t
            tick()
          }
        },
      })

      const pngs = collectPngPaths(res.stdout, workspace)
      const seconds = ((Date.now() - started) / 1000).toFixed(1)

      // `settled` runs were force-finished after the .png line appeared: the
      // exit code is unknown (null), so judge by the artefacts instead.
      if (res.code !== 0 && !(res.settled && pngs.length > 0)) {
        if (beat) clearInterval(beat)
        const detail = tailLines(res.stderr || res.stdout, 14)
        return {
          status: 'failed',
          detail: `moss-gen.ps1 -Action ${params.action} 退出码 ${res.code}\n${detail}`,
        }
      }
      if (handle) {
        try {
          handle.updateProgress(`done · ${pngs.length} 张 · ${seconds}s`)
        } catch {
          /* ignore */
        }
      }
      if (beat) clearInterval(beat)
      return {
        status: 'completed',
        detail: [
          `MOSS ${params.action} 完成：${seconds}s`,
          pngs.length ? pngs.map((p) => `![${params.summary}](${p})`).join('\n') : '(未在输出里找到 png 路径)',
          pngs.length ? `\n落盘：${pngs.join('\n')}` : '',
          tailLines(res.stdout, 10),
        ].filter(Boolean).join('\n'),
        data: { paths: pngs, seconds: Number(seconds), summary: params.summary },
      }
    } catch (e) {
      if (beat) clearInterval(beat)
      return { status: 'failed', detail: `调用失败：${e?.message || String(e)}` }
    }
  }

  if (!jobs || owner === undefined) {
    const out = await execute(null)
    return { text: out.detail ?? '' }
  }

  const jobSpec = {
    kind: `moss-${params.action}`,
    label,
    owner,
    run: (handle) => execute(handle),
  }

  let jobId
  try {
    jobId = jobs.start(jobSpec)
  } catch {
    try {
      const unowned = { ...jobSpec }
      delete unowned.owner
      jobId = jobs.start(unowned)
    } catch (e) {
      // 宿主没装 job controller（例如会话预设没带 dsh-tool-jobs）：直接同步跑完，
      // 出图与判废照常，只是没有进度条。绝不让生图因为"没有进度条"失败。
      log('jobs unavailable, running inline:', e?.message || String(e))
      const out = await execute(null)
      return { text: out.detail ?? out.text ?? '' }
    }
  }

  return {
    text: [
      `已开始：${label}`,
      `job id: ${jobId}`,
      '进度条显示在任务状态旁；完成后用 job_output 读取结果与落盘路径。',
    ].join('\n'),
  }
}

// ---------------------------------------------------------------------------
// Tools
// ---------------------------------------------------------------------------

const statusTool = {
  name: 'moss_status',
  description:
    '查看 MOSS 生图线状态：ComfyUI(:8188) 是否在线、显存占用、已装权重清单（unet/clip/vae/lora）。' +
    'ComfyUI 没开时会如实报出来，不会自动启动。',
  parameters: noParams,
  output: textOutput,
  async execute(_args, exec) {
    const r = await runShort(exec, 'status', [], 180000)
    return { text: r.text }
  },
}

const modelsTool = {
  name: 'moss_models',
  description:
    '列出 MOSS 可用的权重：diffusion_models（含 NVFP4 4.28G / bf16 9.5G）、text_encoders、vae、loras' +
    '（8步DMD / 4步turbo / edit / color-depth / hires）、编码器适配器。换 -Unet / -LoraName / -EditLora 前先查这个。',
  parameters: noParams,
  output: textOutput,
  async execute(_args, exec) {
    const r = await runShort(exec, 'models', [], 180000)
    return { text: r.text }
  },
}

const genTool = {
  name: 'moss_gen',
  description:
    'MOSS-Image 文生图（后台 job + 实时进度条）。MOSS 的提示词是**自然语言长句**，不是 SD 的 tag 串；' +
    '要画面里出现准确的中文/英文文字，就把原文写进 prompt（末尾别紧跟标点，否则标点会被当成正文画上去）。' +
    'Tiers: 25 steps / CFG 2.5 (standard), 50 steps / CFG 3.0 (max quality), 8 steps / CFG 1.0 with the DMD LoRA (fast). ' +
    'Spectrum acceleration is inserted automatically; depth/color control turns DMD and Spectrum off.',
  parameters: {
    type: 'object',
    additionalProperties: false,
    required: ['prompt', 'summary'],
    properties: {
      prompt: { type: 'string', description: '自然语言描述（中文可直接写）。要渲染的文字用引号框住。' },
      summary: { type: 'string', description: '3-15 字中文概括，用作文件名前缀，例如「春风奶茶招牌」' },
      negative: { type: 'string', description: '负向提示词；默认已含 worst quality / bad anatomy 等' },
      width: { type: 'number', description: '宽度（16 的倍数），默认 1024' },
      height: { type: 'number', description: '高度（16 的倍数），默认 1024' },
      steps: { type: 'number', description: '采样步数：8=DMD 快档 / 25=标准 / 50=高质量' },
      cfg: { type: 'number', description: 'CFG：8 步档用 1.0，25/50 步用 2.5–3.0' },
      seed: { type: 'number', description: '随机种子；-1 = 随机' },
      sampler: { type: 'string', description: '采样器：er_sde（8步DMD）/ euler（标准与满血）' },
      scheduler: { type: 'string', description: '调度器：simple（DMD）/ normal（标准与满血）' },
      lora: { type: 'string', description: '额外 LoRA 文件名（可省略扩展名），如 moss_image_sft_4step_v2.0.safetensors' },
      noLora: { type: 'boolean', description: 'true = 不挂任何 LoRA（走官方满血配方）' },
      loraStrength: { type: 'number', description: 'LoRA 强度，默认 1.0' },
      unet: { type: 'string', description: 'DiT 权重文件名，默认 NVFP4（moss_image_sft_nvfp4.safetensors）' },
      clipName: { type: 'string', description: '文本编码器文件名，默认 qwen3.5_9b_w4a8_gptq.safetensors' },
      vaeName: { type: 'string', description: 'VAE 文件名，默认 flux2-vae_small.safetensors' },
      layout: { type: 'string', description: 'layout JSON（内联字符串或 .json 路径），用于把多块文字钉在指定位置' },
      initImage: { type: 'string', description: '图生图底图路径（与 -Denoise 搭配）；只做整体重绘时用，精确改局部请用 moss_edit' },
      denoise: { type: 'number', description: '图生图重绘强度 0–1：0.5 保构图改字 / 0.6–0.7 换装换景' },
      depthMap: { type: 'string', description: '深度图路径（白=近 黑=远），锁构图与前后层次' },
      colorMap: { type: 'string', description: '色块图路径，锁区域色调' },
      tile: {
        type: 'string',
        description: 'tile 控制图路径（放大/精修用）：给它一张糊图，采样器重造纹理但钉死构图。会关掉 DMD，prompt 要跟原图内容一致',
      },
      tileStrength: { type: 'number', description: 'tile 强度 0–10，默认 1.0；0 = 相当于不控制' },
      tileEnd: { type: 'number', description: 'tile 生效到第几步（0–1），默认 1.0' },
      ctrlStrength: { type: 'number', description: '控制强度，默认 1.0' },
      ctrlEnd: { type: 'number', description: '控制生效到第几步（0–1），默认 1.0' },
      noSpectrum: { type: 'boolean', description: 'true = 关掉 Spectrum 加速（用于 A/B 对照）' },
      slgSingleLayer: { type: 'number', description: 'SLG 单层跳过的层号，默认 22；4 步 turbo 档要传 -1 关掉' },
      shift: { type: 'number', description: '保持 0。非 0 会插 ModelSamplingSD3，MOSS 会出现整幅彩色雪花' },
      qc: {
        type: 'boolean',
        description: 'true = run the configured QC hook on each saved image (needs DESK_CLI, see docs/parameters.md): PASS/FAIL plus the hit list come back with the job log',
      },
      qcSamples: { type: 'number', description: '判废采样次数，默认 3（2/3 一致才算真缺陷）' },
      qcMinHits: { type: 'number', description: '多数票门槛，默认 2' },
      qcFocus: { type: 'string', description: '额外关注点，例如「招牌文字」「左手」' },
      qcAll: { type: 'boolean', description: 'true = widen the label set from hard signals to every category' },
      qcReview: { type: 'boolean', description: 'true = hand a rejected image to review.ps1 next to the script (optional hook)' },
      noStart: { type: 'boolean', description: 'true = 不自动启动 ComfyUI（服务已在跑时用）' },
      outDir: { type: 'string', description: '出图目录，默认 MOSS-Picture' },
      timeoutSec: { type: 'number', description: '单次生成超时秒数，默认 1200' },
    },
  },
  output: textOutput,
  async execute(args, exec) {
    const action = 'gen'
    const prompt = String(args?.prompt ?? '').trim()
    if (prompt === '') return { text: 'moss_gen 需要 prompt。' }

    const steps = clampInt(args?.steps, 25, 1, 200)
    const width = align16(args?.width, 1024)
    const height = align16(args?.height, 1024)
    const summary = normalizeSummary(args?.summary, 'MOSS出图')

    const psArgs = ['-Action', action, '-Prompt', prompt]
    pushArg(psArgs, 'Negative', args?.negative)
    psArgs.push('-Width', String(width), '-Height', String(height), '-Steps', String(steps))
    pushArg(psArgs, 'Cfg', args?.cfg)
    pushArg(psArgs, 'Seed', args?.seed ?? -1)
    psArgs.push('-Summary', summary)
    pushArg(psArgs, 'Sampler', args?.sampler)
    pushArg(psArgs, 'Scheduler', args?.scheduler)
    pushArg(psArgs, 'LoraName', args?.lora)
    pushArg(psArgs, 'NoLora', args?.noLora)
    pushArg(psArgs, 'LoraStrength', args?.loraStrength)
    pushArg(psArgs, 'Unet', args?.unet)
    pushArg(psArgs, 'ClipName', args?.clipName)
    pushArg(psArgs, 'VaeName', args?.vaeName)
    pushArg(psArgs, 'Layout', args?.layout)
    pushArg(psArgs, 'InitImage', args?.initImage)
    pushArg(psArgs, 'Denoise', args?.denoise)
    pushArg(psArgs, 'DepthMap', args?.depthMap)
    pushArg(psArgs, 'ColorMap', args?.colorMap)
    pushArg(psArgs, 'CtrlStrength', args?.ctrlStrength)
    pushArg(psArgs, 'CtrlEnd', args?.ctrlEnd)
    pushArg(psArgs, 'Tile', args?.tile)
    pushArg(psArgs, 'TileStrength', args?.tileStrength)
    pushArg(psArgs, 'TileEnd', args?.tileEnd)
    pushArg(psArgs, 'NoSpectrum', args?.noSpectrum)
    pushArg(psArgs, 'SlgSingleLayer', args?.slgSingleLayer)
    pushArg(psArgs, 'Shift', args?.shift)
    // 出图即判废：判废跑在打印路径之前，结果随任务日志一起回到会话里
    pushArg(psArgs, 'Qc', args?.qc)
    if (args?.qc) {
      pushArg(psArgs, 'QcSamples', args?.qcSamples)
      pushArg(psArgs, 'QcMinHits', args?.qcMinHits)
      pushArg(psArgs, 'QcFocus', args?.qcFocus)
      pushArg(psArgs, 'QcAll', args?.qcAll)
      pushArg(psArgs, 'QcReview', args?.qcReview)
    }
    pushArg(psArgs, 'NoStart', args?.noStart)
    pushArg(psArgs, 'OutDir', args?.outDir || cfg.outputDir)
    const timeoutSec = clampInt(args?.timeoutSec, cfg.timeoutSec, 60, 7200)
    psArgs.push('-TimeoutSec', String(timeoutSec))

    const out = await runGeneration(exec, {
      action, args: psArgs, width, height, steps, summary, timeoutSec,
    })
    return { text: out.text }
  },
}

const editTool = {
  name: 'moss_edit',
  description:
    'MOSS 参考图编辑：给一张图和一句修改指令，画面其余部分**逐像素保留**（不是重绘）。' +
    '擅长换背景/换衣服/改局部颜色道具/改表情/提画质/加文字；做不了「整身换装 + 复杂新场景」那类整图重构（那种用 moss_gen 的 initImage+denoise 0.6-0.7）。' +
    '指令里要渲染的文字用引号框住，且后面别紧跟标点（句号会被当成正文画上去）。',
  parameters: {
    type: 'object',
    additionalProperties: false,
    required: ['initImage', 'prompt', 'summary'],
    properties: {
      initImage: { type: 'string', description: '源图路径（绝对或相对工作区）' },
      extraRef: {
        type: 'array',
        items: { type: 'string' },
        description: '额外参考图路径（同一角色的其它角度，最多再给 9 张）。注意：参考图越多越会压住指令，只适合锁角色，不适合换场景',
      },
      tile: {
        type: 'string',
        description: 'tile 控制图（可选）：把结果钉在某个构图上并重造纹理，放大/精修时用',
      },
      tileStrength: { type: 'number', description: 'tile 强度 0–10，默认 1.0' },
      prompt: { type: 'string', description: '修改指令，例如「把领带改成深红色，其余一切保持不变。」' },
      summary: { type: 'string', description: '3-15 字中文概括，用作文件名前缀' },
      editFormat: {
        type: 'string',
        enum: ['Moss-Image-Edit', 'ai-toolkit', 'ai-toolkit (kv_cache off)'],
        description: '编辑格式，默认 Moss-Image-Edit',
      },
      editStrength: { type: 'number', description: 'edit LoRA 强度，默认 1.0' },
      imageStrength: { type: 'number', description: '参考图影响力 0–1，默认 1.0；想更松一点用 0.85–0.9' },
      width: { type: 'number', description: '输出宽度（16 的倍数），默认跟随源图' },
      height: { type: 'number', description: '输出高度（16 的倍数），默认跟随源图' },
      steps: { type: 'number', description: '步数，默认 25' },
      cfg: { type: 'number', description: 'CFG，默认 2.5' },
      seed: { type: 'number', description: '随机种子，-1 = 随机' },
      negative: { type: 'string', description: '负向提示词' },
      qc: { type: 'boolean', description: 'true = run the QC hook after editing (confirms the untouched area is intact and seam-free)' },
      qcSamples: { type: 'number', description: '判废采样次数，默认 3' },
      qcMinHits: { type: 'number', description: '多数票门槛，默认 2' },
      qcFocus: { type: 'string', description: '额外关注点，例如「领带边缘接缝」' },
      qcAll: { type: 'boolean', description: 'true = widen the label set from hard signals to every category' },
      qcReview: { type: 'boolean', description: 'true = hand a rejected image to the review hook' },
      noStart: { type: 'boolean', description: 'true = 不自动启动 ComfyUI' },
      outDir: { type: 'string', description: '出图目录，默认 MOSS-Picture' },
      timeoutSec: { type: 'number', description: '超时秒数，默认 1200' },
    },
  },
  output: textOutput,
  async execute(args, exec) {
    const initImage = String(args?.initImage ?? '').trim()
    const prompt = String(args?.prompt ?? '').trim()
    if (initImage === '') return { text: 'moss_edit 需要 initImage（源图路径）。' }
    if (prompt === '') return { text: 'moss_edit 需要 prompt（修改指令）。' }

    const steps = clampInt(args?.steps, 25, 1, 200)
    const width = args?.width ? align16(args.width, 1024) : undefined
    const height = args?.height ? align16(args.height, 1024) : undefined
    const summary = normalizeSummary(args?.summary, 'MOSS编辑')

    const psArgs = ['-Action', 'edit', '-InitImage', initImage, '-Prompt', prompt, '-Summary', summary]
    psArgs.push('-Steps', String(steps))
    pushArg(psArgs, 'Cfg', args?.cfg)
    pushArg(psArgs, 'Seed', args?.seed ?? -1)
    pushArg(psArgs, 'Negative', args?.negative)
    pushArg(psArgs, 'EditFormat', args?.editFormat)
    pushArg(psArgs, 'EditStrength', args?.editStrength)
    pushArg(psArgs, 'EditImageStrength', args?.imageStrength)
    pushListArg(psArgs, 'ExtraRef', args?.extraRef)
    pushArg(psArgs, 'Tile', args?.tile)
    pushArg(psArgs, 'TileStrength', args?.tileStrength)
    if (width) psArgs.push('-Width', String(width))
    if (height) psArgs.push('-Height', String(height))
    pushArg(psArgs, 'Qc', args?.qc)
    if (args?.qc) {
      pushArg(psArgs, 'QcSamples', args?.qcSamples)
      pushArg(psArgs, 'QcMinHits', args?.qcMinHits)
      pushArg(psArgs, 'QcFocus', args?.qcFocus)
      pushArg(psArgs, 'QcAll', args?.qcAll)
      pushArg(psArgs, 'QcReview', args?.qcReview)
    }
    pushArg(psArgs, 'NoStart', args?.noStart)
    pushArg(psArgs, 'OutDir', args?.outDir || cfg.outputDir)
    const timeoutSec = clampInt(args?.timeoutSec, cfg.timeoutSec, 60, 7200)
    psArgs.push('-TimeoutSec', String(timeoutSec))

    const out = await runGeneration(exec, {
      action: 'edit',
      args: psArgs,
      width: width ?? 0,
      height: height ?? 0,
      steps,
      summary,
      timeoutSec,
    })
    return { text: out.text }
  },
}

const stopTool = {
  name: 'moss_stop',
  description: '停掉 ComfyUI(:8188) 并释放显存。下次 moss_gen 会自动重新拉起。',
  parameters: noParams,
  output: textOutput,
  async execute(_args, exec) {
    const r = await runShort(exec, 'stop', [], 120000)
    return { text: r.text }
  },
}

const TOOLS = [statusTool, modelsTool, genTool, editTool, stopTool]

// ---------------------------------------------------------------------------
// Plugin entry
// ---------------------------------------------------------------------------

export function apply(ctx, config = {}) {
  if (typeof ctx?.logger?.info === 'function') state.logger = ctx.logger
  else if (typeof ctx?.logger?.log === 'function') state.logger = ctx.logger
  state.jobs = ctx?.jobs

  for (const key of Object.keys(DEFAULTS)) {
    if (config && config[key] !== undefined && config[key] !== null) cfg[key] = config[key]
  }
  cfg.timeoutSec = clampInt(cfg.timeoutSec, DEFAULTS.timeoutSec, 60, 7200)

  if (cfg.enabled === false) {
    log('[moss-suite] disabled by config')
    return
  }

  if (!ctx?.tools?.register) {
    log('[moss-suite] ctx.tools 不可用，跳过注册')
    return
  }

  const disposers = []
  const skipped = []
  for (const tool of TOOLS) {
    try {
      disposers.push(ctx.tools.register(tool))
    } catch (e) {
      skipped.push(`${tool.name}(${String((e && e.message) || e)})`)
    }
  }
  log(
    `[moss-suite] 已注册 ${disposers.length} 个工具：${TOOLS.map((t) => t.name).join(', ')}` +
      (skipped.length ? `；跳过 ${skipped.join(', ')}` : ''),
  )

  return () => {
    for (const d of disposers) {
      try {
        typeof d === 'function' ? d() : d?.dispose?.()
      } catch {
        /* ignore */
      }
    }
  }
}

export { DEFAULTS }
