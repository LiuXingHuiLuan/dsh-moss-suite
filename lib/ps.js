/**
 * Spawn helper for the workspace PowerShell entry points.
 *
 * The MOSS pipeline lives in `moss-gen.ps1` (the single source of truth for
 * the ComfyUI graph). This plugin deliberately does NOT re-implement that graph
 * in JavaScript: two implementations of the same graph drift apart the first
 * time a parameter changes. The plugin's job is packaging — argument
 * validation, background jobs, progress, output collection.
 *
 * @module dsh-moss-suite/lib/ps
 */

import { spawn } from 'node:child_process'
import fs from 'node:fs'
import path from 'node:path'

const DEFAULT_TIMEOUT_MS = 30 * 60 * 1000

/**
 * Resolve the PowerShell executable.
 *
 * `pwsh` is often absent on PATH even where PowerShell 7 is installed, so
 * spawning the literal 'pwsh' can fail with ENOENT. Prefer 7 when present, then
 * fall back to Windows PowerShell 5.1 — the scripts run under both (UTF-8 BOM +
 * explicit UTF-8 request bodies).
 */
function resolveShell() {
  const explicit = String(process.env.DSH_PWSH || '').trim()
  if (explicit !== '' && fs.existsSync(explicit)) return explicit

  if (process.platform !== 'win32') return 'pwsh'

  const candidates = [
    'C:\\Program Files\\PowerShell\\7\\pwsh.exe',
    'C:\\Program Files\\PowerShell\\7-preview\\pwsh.exe',
    path_join(process.env.LOCALAPPDATA, 'Microsoft\\WindowsApps\\pwsh.exe'),
    'C:\\Program Files\\PowerShell\\6\\pwsh.exe',
  ]
  for (const c of candidates) {
    if (c && fs.existsSync(c)) return c
  }
  // Windows PowerShell 5.1 ships with the OS.
  return 'C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe'
}

function path_join(base, rel) {
  if (!base) return ''
  return `${base.replace(/[\\/]+$/, '')}\\${rel}`
}

/**
 * Run `pwsh -File <script> <args...>` and stream stdout lines.
 *
 * @param {string} scriptPath absolute path to the .ps1
 * @param {string[]} args       already-validated argument vector (no shell quoting)
 * @param {object} [options]
 * @param {string} [options.cwd]
 * @param {number} [options.timeoutMs]  0 / negative disables the timer
 * @param {(line: string) => void} [options.onLine]
 * @param {RegExp} [options.settleOn]
 *   Lines that mean "the work is done, the script may hang afterwards".
 *   `moss-gen.ps1 -Action start` launches ComfyUI with `Start-Process`; the
 *   python server inherits the PowerShell stdout pipe, so Node's `close` event
 *   never fires and the run stays pending forever (the short actions return
 *   fine, `start` hangs indefinitely). Matching lines arm a grace timer
 *   that kills the shell and force-resolves the promise.
 * @param {number} [options.settleGraceMs] quiet period before force-killing
 * @returns {Promise<{ code: number|null, stdout: string, stderr: string, settled?: boolean }>}
 */
export function runPwsh(scriptPath, args = [], options = {}) {
  const { cwd, timeoutMs = DEFAULT_TIMEOUT_MS, onLine, settleOn, settleGraceMs = 3000 } = options

  return new Promise((resolve, reject) => {
    let child
    try {
      child = spawn(
        resolveShell(),
        ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', scriptPath, ...args],
        { cwd, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] },
      )
    } catch (e) {
      reject(e)
      return
    }

    let stdout = ''
    let stderr = ''
    let pending = ''
    let settled = false
    let timer = null
    let settleTimer = null
    let forceTimer = null

    const finish = (fn, value) => {
      if (settled) return
      settled = true
      if (timer) clearTimeout(timer)
      if (settleTimer) clearTimeout(settleTimer)
      if (forceTimer) clearTimeout(forceTimer)
      fn(value)
    }

    // Resolve without waiting for `close`: when ComfyUI inherited the stdout
    // pipe, `close` will never fire and the promise would stay pending.
    const forceResolve = () => finish(resolve, { code: null, stdout, stderr, settled: true })

    const armSettle = (line) => {
      if (!settleOn) return
      let hit = false
      try {
        hit = settleOn.test(line)
      } catch {
        return
      }
      if (!hit) return
      if (settleTimer) clearTimeout(settleTimer)
      settleTimer = setTimeout(() => {
        try {
          child.kill()
        } catch {
          /* already gone */
        }
        forceTimer = setTimeout(forceResolve, 1500)
        forceTimer.unref?.()
      }, settleGraceMs)
      settleTimer.unref?.()
    }

    const pump = (chunk, isErr) => {
      const text = chunk.toString('utf8')
      if (isErr) stderr += text
      else stdout += text
      pending += text
      const lines = pending.split(/\r?\n/)
      pending = lines.pop() ?? ''
      for (const line of lines) {
        if (line.trim() === '') continue
        armSettle(line)
        if (typeof onLine === 'function') {
          try {
            onLine(line)
          } catch {
            /* a progress callback must never break the run */
          }
        }
      }
    }

    child.stdout?.on('data', (c) => pump(c, false))
    child.stderr?.on('data', (c) => pump(c, true))

    child.on('error', (e) => finish(reject, e))
    child.on('close', (code) => {
      if (pending.trim() !== '' && typeof onLine === 'function') {
        try {
          onLine(pending)
        } catch {
          /* ignore */
        }
      }
      finish(resolve, { code, stdout, stderr })
    })

    if (timeoutMs > 0) {
      timer = setTimeout(() => {
        try {
          child.kill()
        } catch {
          /* ignore */
        }
        finish(reject, new Error(`pwsh timeout after ${Math.round(timeoutMs / 1000)}s`))
      }, timeoutMs)
      timer.unref?.()
    }
  })
}

/**
 * Pull every .png path out of a run's output.
 *
 * `moss-gen.ps1` prints the saved file as a *relative* path
 * (`MOSS-Picture\<summary>_001.png`), so matching only `X:\...` misses it —
 * which is exactly the bug that made the first plugin run report "未找到 png".
 * Relative hits are resolved against the workspace.
 */
export function collectPngPaths(stdout, baseDir = process.cwd()) {
  const text = String(stdout || '')
  const out = []
  const seen = new Set()

  const push = (raw) => {
    let p = String(raw || '').trim().replace(/^["']+|["']+$/g, '')
    if (p === '') return
    if (!/^[A-Za-z]:[\\/]/.test(p)) p = path.resolve(baseDir, p)
    if (seen.has(p)) return
    seen.add(p)
    out.push(p)
  }

  // Preferred channel: `@@SAVED@@ <base64>` markers. PowerShell 5.1 emits
  // non-ASCII stdout as GBK even through a pipe, so a Chinese summary comes
  // back as mojibake ("挂起修复验证" → "鎸傝捣淇楠岃瘉") while the file on disk is
  // correct. Base64 survives any code page.
  let sawMarker = false
  for (const m of text.match(/@@SAVED@@\s+([A-Za-z0-9+/=]+)/g) || []) {
    const b64 = m.replace(/^@@SAVED@@\s+/, '')
    try {
      push(Buffer.from(b64, 'base64').toString('utf8'))
      sawMarker = true
    } catch {
      /* ignore a malformed marker */
    }
  }
  if (sawMarker) return out

  const absolutes = text.match(/[A-Za-z]:\\[^\r\n"'<>|*?]*?\.png/gi) || []
  for (const m of absolutes) push(m)

  // A relative hit that is merely the tail of an absolute hit (matching starts
  // after the drive colon) must not be resolved a second time.
  const absList = absolutes.map((a) => a.trim())
  for (const m of text.match(/(?:[^\s"'<>|*?:\\]+\\)+[^\s"'<>|*?:\\]+\.png/gi) || []) {
    const raw = m.trim()
    if (absList.some((a) => a === raw || a.endsWith(`\\${raw}`) || a.includes(raw))) continue
    push(raw)
  }
  return out
}

/** Last few meaningful lines, for quoting a failure back to the caller. */
export function tailLines(text, n = 12) {
  return String(text || '')
    .split(/\r?\n/)
    .map((l) => l.trimEnd())
    .filter((l) => l.trim() !== '')
    .slice(-n)
    .join('\n')
}
