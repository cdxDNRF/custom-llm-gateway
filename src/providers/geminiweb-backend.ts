/**
 * **Gemini Web 本地后端管理**（`geminiweb` 渠道）。
 *
 * ## 这个渠道是什么
 *
 * 用 **Gemini 网页端（gemini.google.com）的登录态 Cookie** 调用网页版额度
 * （Gemini Pro / Ultra 订阅的网页配额），而不是 API Key / Code Assist / Vertex 的额度。
 *
 * 网页端协议是逆向出来的私有协议，本项目**不自己实现**，而是复用开源后端
 * [`gemini-web2api-go`](https://github.com/zexadev/gemini-web2api-go)（Go 单文件程序，
 * 把网页端包装成 OpenAI 兼容的 `/v1/chat/completions`）。预编译二进制取自
 * [BUKOWSKIREAL/magpie-gemini-web](https://github.com/BUKOWSKIREAL/magpie-gemini-web)
 * 的发行页（基于上游 v4.33.0 的优化构建），**固定版本 + SHA-256 校验**；
 * 下载、数据目录布局、Cookie 导入流程均参考该项目的 `lib/native.mjs` / `lib/setup.mjs`（MIT）。
 *
 * ## 安全边界
 *
 * - 后端只监听 `127.0.0.1`，API Key / 管理口令由本模块随机生成，存 `secrets.json`（0600）。
 * - Cookie 只存在后端自己的数据库（`gemini.db`），网关侧凭据里只记**后端账号 id**，
 *   不复制 Cookie 本体（少一份泄露面）。
 * - 二进制每次启动前都比对 SHA-256，不符则拒绝启动。
 *
 * ## 代理
 *
 * 后端**不读系统代理 / `HTTP_PROXY`**。国内访问 Google 需要代理时，通过后端管理 API 的
 * 代理池配置（见 {@link GeminiWebBackend.ensureProxy}）。
 */
import { spawn, type ChildProcess } from 'node:child_process'
import { createHash, randomBytes } from 'node:crypto'
import {
  chmodSync,
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import net from 'node:net'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { ProxyAgent, fetch as undiciFetch } from 'undici'

/** 钉住的后端版本（与 magpie-gemini-web 的 `lib/backend-release.json` 一致）。 */
export const GEMINI_WEB_BACKEND_VERSION = '4.33.0-magpie.1'

const RELEASE_BASE
  = 'https://github.com/BUKOWSKIREAL/magpie-gemini-web/releases/download/backend-v4.33.0-magpie.1/'

/** 各平台二进制的固定哈希（来源同上，逐字抄自发行清单）。 */
export const GEMINI_WEB_PINS: Readonly<Record<string, { asset: string; sha256: string }>> = {
  'darwin-arm64': {
    asset: 'gemini-web2api-go_v4.33.0-magpie.1_darwin_arm64',
    sha256: '1ef43920c217c5f9f874476cea9e466c0dc9d5ed0b64827d20bcb82d76d7338d',
  },
  'darwin-x64': {
    asset: 'gemini-web2api-go_v4.33.0-magpie.1_darwin_amd64',
    sha256: 'd7828441a3590a850ea156afb6abe24fe018ac2f2efa303808018a33bb95cda5',
  },
  'linux-x64': {
    asset: 'gemini-web2api-go_v4.33.0-magpie.1_linux_amd64',
    sha256: 'b679d1e5388dbf31b17064596f83489039c346bcedffb219dd43d9329accfaa6',
  },
  'linux-arm64': {
    asset: 'gemini-web2api-go_v4.33.0-magpie.1_linux_arm64',
    sha256: 'fe67bdd577d051246c058c7fbcc13e998979ecd154412bdd85a71c6505ec5849',
  },
  'win32-x64': {
    asset: 'gemini-web2api-go_v4.33.0-magpie.1_windows_amd64.exe',
    sha256: '7e8f0854f68ae34772f0ed83156634311496034f677da199b55ce3f6f632fadc',
  },
  'win32-arm64': {
    asset: 'gemini-web2api-go_v4.33.0-magpie.1_windows_arm64.exe',
    sha256: '9928f1dcd571ee03ade08daee285697d6a4acfee293984a719e1c4007bf5d7ca',
  },
}

/** 默认端口（与上游一致）；被占用时自动顺延并写回 config.json。 */
const DEFAULT_PORT = 8083
const ADMIN_TIMEOUT_MS = 60_000
const START_TIMEOUT_MS = 30_000

export interface GeminiWebLog {
  info?: (message: string) => void
  warn?: (message: string) => void
}

/**
 * 后端数据目录：环境变量 `GEMINI_WEB_DATA_DIR` 优先，否则 `<仓库根>/data/gemini-web`。
 *
 * ⚠️ 默认放仓库内（用户 2026-11-29 指定；已 gitignore），不放 C 盘用户目录。
 */
export function resolveGeminiWebDataDir(env: NodeJS.ProcessEnv = process.env): string {
  const fromEnv = env.GEMINI_WEB_DATA_DIR
  if (fromEnv !== undefined && fromEnv.trim().length > 0) return path.resolve(fromEnv.trim())
  const here = path.dirname(fileURLToPath(import.meta.url))
  return path.resolve(here, '..', '..', 'data', 'gemini-web')
}

function sha256File(file: string): string {
  return createHash('sha256').update(readFileSync(file)).digest('hex')
}

/** 当前平台的固定二进制；没有对应构建时抛出可读错误。 */
export function pinnedGeminiWebBinary(
  platform: string = process.platform,
  arch: string = process.arch,
): { url: string; sha256: string } {
  const pin = GEMINI_WEB_PINS[`${platform}-${arch}`]
  if (pin === undefined) {
    throw new Error(`gemini-web2api-go ${GEMINI_WEB_BACKEND_VERSION} 没有 ${platform}/${arch} 的构建`)
  }
  return { url: RELEASE_BASE + pin.asset, sha256: pin.sha256 }
}

function isPortFree(port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const server = net.createServer()
    server.once('error', () => resolve(false))
    server.once('listening', () => server.close(() => resolve(true)))
    server.listen(port, '127.0.0.1')
  })
}

async function pickPort(preferred: number): Promise<number> {
  for (let offset = 0; offset < 50; offset += 1) {
    if (await isPortFree(preferred + offset)) return preferred + offset
  }
  throw new Error(`找不到可用端口（从 ${preferred} 起连续 50 个都被占用）`)
}

/** 下载并校验；先直连，失败且给了代理时再走代理（降级必须如实记日志）。 */
async function downloadVerified(
  url: string,
  expectedSha256: string,
  tmpFile: string,
  proxy: string | undefined,
  log: GeminiWebLog,
): Promise<void> {
  const attempt = async (via: string | undefined): Promise<void> => {
    const stall = new AbortController()
    let timer: ReturnType<typeof setTimeout> | undefined
    const rearm = (): void => {
      if (timer !== undefined) clearTimeout(timer)
      timer = setTimeout(() => stall.abort(new Error('下载 60 秒内没有收到数据')), 60_000)
    }
    const chunks: Uint8Array[] = []
    try {
      rearm()
      const response = via === undefined
        ? await fetch(url, { signal: stall.signal, redirect: 'follow' })
        : await undiciFetch(url, {
          signal: stall.signal,
          redirect: 'follow',
          dispatcher: new ProxyAgent({ uri: via }),
        })
      if (!response.ok || response.body === null) {
        throw new Error(`HTTP ${response.status}`)
      }
      for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
        chunks.push(chunk)
        rearm()
      }
    } finally {
      if (timer !== undefined) clearTimeout(timer)
    }
    writeFileSync(tmpFile, Buffer.concat(chunks))
  }

  try {
    await attempt(undefined)
    log.info?.('[geminiweb] 后端二进制下载：直连成功（未使用代理）')
  } catch (directError) {
    if (proxy === undefined) {
      throw new Error(`下载后端失败（直连）：${String(directError)}`)
    }
    log.warn?.(`[geminiweb] 直连下载失败（${String(directError)}），改走本机代理 ${proxy}`)
    try {
      await attempt(proxy)
      log.info?.(`[geminiweb] 后端二进制下载：已通过代理 ${proxy} 成功`)
    } catch (proxyError) {
      throw new Error(`下载后端失败（直连：${String(directError)}；代理：${String(proxyError)}）`)
    }
  }
  const actual = sha256File(tmpFile)
  if (actual !== expectedSha256) {
    rmSync(tmpFile, { force: true })
    throw new Error(`后端二进制 SHA-256 不符：期望 ${expectedSha256}，实际 ${actual}`)
  }
}

export interface GeminiWebCookieAccount {
  id: number
  label?: string
  authuser?: number
  status?: string
  health?: string
  fail_count?: number
  last_error?: string
  last_ok_at?: number
  last_used_at?: number
  proxy_name?: string
  has_osid?: boolean
  has_1psidts?: boolean
  [key: string]: unknown
}

export interface GeminiWebProxyInfo {
  id: number
  name?: string
  url?: string
  enabled?: boolean
  fail_count?: number
  last_error?: string
}

export interface GeminiWebCheckResult {
  ok: boolean
  detail: string
  proxyName?: string
  tookMs?: number
}

export type GeminiWebProxyRecoveryAction = 'reset' | 'held' | 'disabled' | 'empty' | 'stuck' | 'error' | 'retried'

export interface GeminiWebProxyRecovery {
  action: GeminiWebProxyRecoveryAction
  origin: string
  ids?: number[]
  backoffMs?: number
  already?: boolean
  message?: string
}

export const GEMINI_WEB_PROXY_RECOVERY_BACKOFF_MS = 60_000

/**
 * 识别后台代理池彻底不可用时返回的两种 502 错误：
 * - `unavailable`：`proxy_unavailable`（代理全进熔断或已停用）
 * - `dial`：经代理拨号直接被本地代理端口拒绝连接（`connection refused`）
 */
export function classifyGeminiWebProxyFailure(message: string): 'unavailable' | 'dial' | null {
  if (typeof message !== 'string' || message.length === 0) return null
  if (message.includes('proxy_unavailable')) return 'unavailable'
  if (
    message.includes('upstream error:')
    && /connection refused/i.test(message)
    && /proxyconnect|socks connect|proxy/i.test(message)
  ) {
    return 'dial'
  }
  return null
}

function extractDialTarget(message: string): string {
  const v4 = /dial tcp (\d{1,3}(?:\.\d{1,3}){3}):(\d+)/.exec(message)
  if (v4 !== null) return `${v4[1]}:${v4[2]}`
  const v6 = /dial tcp \[([^\]]+)\]:(\d+)/.exec(message)
  if (v6 !== null) return `[${v6[1]}]:${v6[2]}`
  return ''
}

function formatRecoveryWait(backoffMs?: number): string {
  const seconds = Math.max(1, Math.round((backoffMs ?? GEMINI_WEB_PROXY_RECOVERY_BACKOFF_MS) / 1000))
  return seconds % 60 === 0 ? `${seconds / 60} 分钟` : `${seconds} 秒`
}

/** 把代理 502 失败原因与单次自动解封状态翻译成面向用户的中文排障提示。 */
export function explainGeminiWebProxyFailure(
  kind: 'unavailable' | 'dial',
  upstreamMessage: string,
  recovery: Partial<GeminiWebProxyRecovery> = {},
): string {
  const admin = recovery.origin ? `${recovery.origin}/admin` : '本地后端管理面板'
  if (kind === 'dial') {
    const where = extractDialTarget(upstreamMessage)
    const target = where ? `${where} ` : ''
    if (recovery.action === 'retried') {
      return `代理连不上（${target}拒绝连接）。熔断已自动解开并重试一次，请确认 Clash / 本地代理已启动且端口正确（不会自动改走直连）。`
    }
    return `代理连不上（${target}拒绝连接）。请确认 Clash / 本地代理已启动、地址和端口正确（不会自动改走直连）。`
  }
  if (recovery.action === 'disabled') {
    return `代理池里的出口都已停用，请求没有发出。网关不会自动重新启用或改走直连；请到 ${admin} 启用代理后重试。`
  }
  if (recovery.action === 'held') {
    return `代理处于熔断冷却中（默认约 120 分钟）。刚刚已自动重置过一次仍不可用，${formatRecoveryWait(recovery.backoffMs)}内不会重复重置；请检查代理是否正常后稍等再试，或到 ${admin} 手动重置。`
  }
  if (recovery.action === 'error') {
    return `代理处于熔断冷却或停用状态，自动重置失败（${recovery.message || '未知错误'}）。请到 ${admin} 手动重置（不会自动改走直连）。`
  }
  if (recovery.action === 'empty' || recovery.action === 'stuck') {
    return `代理池当前没有可用出口，请求没有发出。请到 ${admin} 检查代理是否启用或仍在熔断（不会自动改走直连）。`
  }
  return `代理已停用或处于熔断冷却中（默认约 120 分钟），请求没有发出。请检查代理或到 ${admin} 重置熔断（不会自动改走直连）。`
}

export interface GeminiWebBackendOptions {
  dataDir: string
  /** 访问 Google 的代理（http/https/socks5）。后端自己不读系统代理，故要写进它的代理池。 */
  proxy?: string | undefined
  log?: GeminiWebLog
  /** 测试注入：覆盖 spawn。 */
  spawnFn?: typeof spawn
}

/**
 * Gemini Web 后端的**安装 / 启停 / 管理 API** 封装。
 *
 * 懒启动：{@link ensureRunning} 在第一次真正需要时（登录 / 读模型 / 发请求）才安装并启动，
 * 未启用该渠道时零开销。
 */
export class GeminiWebBackend {
  private child: ChildProcess | undefined
  private starting: Promise<void> | undefined
  private verifiedHash = false
  private proxyRecoveryHold: { until: number; fingerprint: string; origin: string; backoffMs: number } | undefined
  private proxyLastLift: { until: number; origin: string; backoffMs: number } | undefined
  private proxyRecoveryFlight: Promise<GeminiWebProxyRecovery> | undefined
  private readonly log: GeminiWebLog

  constructor(private readonly options: GeminiWebBackendOptions) {
    this.log = options.log ?? {}
  }

  get dataDir(): string { return this.options.dataDir }

  private get binaryFile(): string {
    return path.join(this.options.dataDir, 'bin', process.platform === 'win32'
      ? 'gemini-web2api-go.exe' : 'gemini-web2api-go')
  }

  private get configFile(): string { return path.join(this.options.dataDir, 'config.json') }
  private get secretsFile(): string { return path.join(this.options.dataDir, 'secrets.json') }

  /** 读 config.json / secrets.json（必须已安装）。 */
  private readSetup(): { port: number; apiKey: string; adminToken: string } {
    const config = JSON.parse(readFileSync(this.configFile, 'utf8')) as { host?: string; port?: number }
    const secrets = JSON.parse(readFileSync(this.secretsFile, 'utf8')) as {
      apiKey?: string
      adminToken?: string
    }
    if (config.host !== '127.0.0.1') {
      throw new Error(`安全校验失败：后端 host 必须是 127.0.0.1，当前为 ${String(config.host)}`)
    }
    if (!Number.isInteger(config.port) || (config.port as number) <= 0 || (config.port as number) > 65535) {
      throw new Error(`config.json 里的端口无效：${String(config.port)}`)
    }
    if (typeof secrets.apiKey !== 'string' || typeof secrets.adminToken !== 'string') {
      throw new Error('secrets.json 格式无效（缺 apiKey / adminToken）')
    }
    return { port: config.port as number, apiKey: secrets.apiKey, adminToken: secrets.adminToken }
  }

  /** 后端地址与凭据（必须已安装）。 */
  endpoint(): { origin: string; baseURL: string; apiKey: string; adminToken: string } {
    const { port, apiKey, adminToken } = this.readSetup()
    const origin = `http://127.0.0.1:${port}`
    return { origin, baseURL: `${origin}/v1`, apiKey, adminToken }
  }

  /** 是否已安装（二进制 + 配置 + 密钥都在）。 */
  isInstalled(): boolean {
    return existsSync(this.binaryFile) && existsSync(this.configFile) && existsSync(this.secretsFile)
  }

  /** 下载校验二进制并生成 config / secrets（已有且哈希一致则跳过）。 */
  async install(): Promise<void> {
    const pin = pinnedGeminiWebBinary()
    const dir = this.options.dataDir
    mkdirSync(path.join(dir, 'bin'), { recursive: true })

    let ready = false
    if (existsSync(this.binaryFile)) ready = sha256File(this.binaryFile) === pin.sha256
    if (!ready) {
      this.log.info?.(`[geminiweb] 正在下载后端 ${GEMINI_WEB_BACKEND_VERSION}：${pin.url}`)
      const tmp = path.join(dir, 'bin', `download.${Date.now()}.${randomBytes(4).toString('hex')}.tmp`)
      try {
        await downloadVerified(pin.url, pin.sha256, tmp, this.options.proxy, this.log)
        renameSync(tmp, this.binaryFile)
        if (process.platform !== 'win32') chmodSync(this.binaryFile, 0o700)
      } finally {
        rmSync(tmp, { force: true })
      }
    }

    if (!existsSync(this.configFile)) {
      const port = await pickPort(DEFAULT_PORT)
      writeFileSync(this.configFile, JSON.stringify({
        host: '127.0.0.1',
        port,
        log_requests: false,
        multi_turn: false,
        temporary_chat: true,
      }, null, 2) + '\n', { mode: 0o600 })
    }
    if (!existsSync(this.secretsFile)) {
      writeFileSync(this.secretsFile, JSON.stringify({
        apiKey: `gw_${randomBytes(32).toString('hex')}`,
        adminToken: randomBytes(32).toString('hex'),
      }, null, 2) + '\n', { mode: 0o600 })
    }
  }

  /** 后端是否已在应答（任何 HTTP 响应都算在线，含 401）。 */
  async isUp(): Promise<boolean> {
    let setup: { port: number; apiKey: string }
    try { setup = this.readSetup() } catch { return false }
    try {
      await fetch(`http://127.0.0.1:${setup.port}/v1/models`, {
        headers: { Authorization: `Bearer ${setup.apiKey}` },
        signal: AbortSignal.timeout(3000),
      })
      return true
    } catch {
      return false
    }
  }

  /** 保证后端已安装并在运行（并发调用共享同一次启动）。 */
  ensureRunning(): Promise<void> {
    if (this.starting !== undefined) return this.starting
    const task = (async (): Promise<void> => {
      if (!this.isInstalled()) await this.install()
      if (await this.isUp()) return
      await this.spawnProcess()
    })().finally(() => { this.starting = undefined })
    this.starting = task
    return task
  }

  private async spawnProcess(): Promise<void> {
    const pin = pinnedGeminiWebBinary()
    if (!this.verifiedHash) {
      const actual = sha256File(this.binaryFile)
      if (actual !== pin.sha256) {
        throw new Error(`后端二进制完整性校验失败：期望 ${pin.sha256}，实际 ${actual}（拒绝启动）`)
      }
      this.verifiedHash = true
    }
    const { port, apiKey, adminToken } = this.readSetup()
    if (!await isPortFree(port)) {
      throw new Error(`后端端口 ${port} 被其它程序占用且不是本后端；请改 ${this.configFile} 里的 port 后重试`)
    }
    const logFd = openSync(path.join(this.options.dataDir, 'backend.log'), 'a')
    try {
      const spawnFn = this.options.spawnFn ?? spawn
      const child = spawnFn(
        this.binaryFile,
        ['--config', this.configFile, '--db', path.join(this.options.dataDir, 'gemini.db')],
        {
          env: { ...process.env, API_KEY: apiKey, ADMIN_TOKEN: adminToken },
          stdio: ['ignore', logFd, logFd],
          windowsHide: true,
        },
      )
      this.child = child
      child.once('exit', (code, signal) => {
        if (this.child === child) this.child = undefined
        this.log.warn?.(`[geminiweb] 后端进程退出（code=${String(code)} signal=${String(signal)}）`)
      })
      child.once('error', (error) => {
        this.log.warn?.(`[geminiweb] 后端进程启动失败：${String(error)}`)
      })
    } finally {
      closeSync(logFd)
    }
    const deadline = Date.now() + START_TIMEOUT_MS
    while (Date.now() < deadline) {
      if (await this.isUp()) {
        this.log.info?.(`[geminiweb] 后端已启动：http://127.0.0.1:${port}`)
        return
      }
      if (this.child === undefined) {
        throw new Error(`后端进程启动后立即退出，详见 ${path.join(this.options.dataDir, 'backend.log')}`)
      }
      await new Promise((resolve) => setTimeout(resolve, 300))
    }
    throw new Error(`后端 ${START_TIMEOUT_MS / 1000} 秒内没有就绪，详见 ${path.join(this.options.dataDir, 'backend.log')}`)
  }

  /** 停止由本进程启动的后端（外部已有的后端不动）。 */
  async stop(): Promise<void> {
    const child = this.child
    if (child === undefined) return
    this.child = undefined
    child.kill()
  }

  /** 一次管理 API 请求（`/admin/api/<path>`）。 */
  async adminCall(
    method: string,
    apiPath: string,
    body?: unknown,
    timeoutMessage?: string,
  ): Promise<Record<string, unknown>> {
    const { origin, adminToken } = this.endpoint()
    let response: Response
    try {
      response = await fetch(`${origin}/admin/api/${apiPath}`, {
        method,
        headers: {
          Authorization: `Bearer ${adminToken}`,
          ...(body === undefined ? {} : { 'Content-Type': 'application/json' }),
        },
        ...(body === undefined ? {} : { body: JSON.stringify(body) }),
        redirect: 'error',
        signal: AbortSignal.timeout(ADMIN_TIMEOUT_MS),
      })
    } catch (error) {
      if (timeoutMessage !== undefined && (error as { name?: string }).name === 'TimeoutError') {
        throw new Error(timeoutMessage)
      }
      throw new Error(`连不上本地 Gemini Web 后端（${origin}）：${String(error)}`)
    }
    let data: Record<string, unknown> = {}
    try { data = await response.json() as Record<string, unknown> } catch { /* 空体 */ }
    if (!response.ok) {
      throw new Error(`本地后端拒绝了请求（HTTP ${response.status}）：${String(data.error ?? 'unknown error')}`)
    }
    return data
  }

  /** 列出后端代理池配置。 */
  async listProxies(): Promise<GeminiWebProxyInfo[]> {
    const data = await this.adminCall('GET', 'proxies')
    const items = Array.isArray(data.items) ? data.items : Array.isArray(data) ? data : []
    return items.filter((item): item is GeminiWebProxyInfo => (
      typeof item === 'object' && item !== null && Number.isInteger((item as { id?: unknown }).id)
    ))
  }

  /** 确保代理在后端代理池里（存在、启用、清零失败计数），返回代理 id。 */
  async ensureProxy(proxy: string): Promise<number | undefined> {
    const items = await this.listProxies()
    const exact = items.find((p) => p.url === proxy && Number.isInteger(p.id))
    if (exact !== undefined) {
      if (exact.enabled === false) await this.adminCall('PATCH', `proxies/${exact.id}`, { enabled: true })
      if ((exact.fail_count ?? 0) > 0) await this.adminCall('POST', `proxies/${exact.id}/reset`)
      return exact.id
    }
    const created = await this.adminCall('POST', 'proxies', { name: 'dsh-llm-gateway', url: proxy, weight: 1 })
    return Number.isInteger(created.id) ? created.id as number : undefined
  }

  /** 对话或检测成功后清除自动重置保护期，后续若代理短暂抽风可立即再自愈一次。 */
  noteProxyHealthy(origin?: string): void {
    const targetOrigin = origin ?? this.endpoint().origin
    if (this.proxyRecoveryHold?.origin === targetOrigin) {
      this.proxyRecoveryHold = undefined
    }
  }

  /** 重置进程内代理熔断恢复状态（仅供测试隔离状态）。 */
  resetProxyRecoveryState(): void {
    this.proxyRecoveryHold = undefined
    this.proxyLastLift = undefined
    this.proxyRecoveryFlight = undefined
  }

  /**
   * 解除被熔断冷却的已启用代理（单次）：
   * 仅针对 `enabled !== false && fail_count > 0` 的代理执行 reset，
   * 绝不启用被用户停用的代理，也不改动 `fallback_direct`；失败后在退避窗口内不重复刷接口。
   */
  async recoverCooledProxies(options: { now?: number; backoffMs?: number } = {}): Promise<GeminiWebProxyRecovery> {
    if (this.proxyRecoveryFlight !== undefined) return this.proxyRecoveryFlight
    const task = this.recoverCooledProxiesOnce(options).finally(() => {
      if (this.proxyRecoveryFlight === task) this.proxyRecoveryFlight = undefined
    })
    this.proxyRecoveryFlight = task
    return task
  }

  private async recoverCooledProxiesOnce(
    options: { now?: number; backoffMs?: number },
  ): Promise<GeminiWebProxyRecovery> {
    const { origin } = this.endpoint()
    const now = options.now ?? Date.now()
    const backoffMs = options.backoffMs ?? GEMINI_WEB_PROXY_RECOVERY_BACKOFF_MS
    const items = await this.listProxies()
    if (items.length === 0) return { action: 'empty', origin }

    const enabled = items.filter((p) => p.enabled !== false)
    const cooled: GeminiWebProxyInfo[] = []
    const seen = new Set<number>()
    for (const proxy of enabled) {
      if (!seen.has(proxy.id) && (proxy.fail_count ?? 0) > 0) {
        seen.add(proxy.id)
        cooled.push(proxy)
      }
    }

    if (cooled.length === 0) {
      if (enabled.length === 0) return { action: 'disabled', origin }
      if (this.proxyLastLift !== undefined && this.proxyLastLift.origin === origin && now < this.proxyLastLift.until) {
        return {
          action: 'reset',
          ids: [],
          origin,
          backoffMs: this.proxyLastLift.backoffMs,
          already: true,
        }
      }
      return { action: 'stuck', origin }
    }

    const fingerprint = cooled.map((p) => p.id).sort((a, b) => a - b).join(',')
    if (
      this.proxyRecoveryHold !== undefined
      && this.proxyRecoveryHold.origin === origin
      && this.proxyRecoveryHold.fingerprint === fingerprint
      && now < this.proxyRecoveryHold.until
    ) {
      return { action: 'held', origin, backoffMs: this.proxyRecoveryHold.backoffMs }
    }

    for (const proxy of cooled) {
      await this.adminCall('POST', `proxies/${proxy.id}/reset`)
    }
    const ids = cooled.map((p) => p.id)
    this.proxyRecoveryHold = { until: now + backoffMs, fingerprint, origin, backoffMs }
    this.proxyLastLift = { until: now + backoffMs, origin, backoffMs }
    return { action: 'reset', ids, origin, backoffMs }
  }

  /** 列出后端里已导入的 Cookie 账号。 */
  async listCookies(): Promise<GeminiWebCookieAccount[]> {
    const data = await this.adminCall('GET', 'cookies')
    const items = Array.isArray(data.items) ? data.items : Array.isArray(data) ? data : []
    return items.filter((item): item is GeminiWebCookieAccount => (
      typeof item === 'object' && item !== null && Number.isInteger((item as { id?: unknown }).id)
    ))
  }

  /** 实测指定后端 Cookie 是否仍可登录 gemini.google.com（不删除账号）。 */
  async checkCookie(id: number): Promise<GeminiWebCheckResult> {
    await this.ensureRunning()
    try {
      const data = await this.adminCall(
        'POST',
        `cookies/${id}/check`,
        undefined,
        `后端 ${ADMIN_TIMEOUT_MS / 1000} 秒内没检测完 Cookie #${id}（多半是代理或网络连不上 gemini.google.com）`,
      )
      return {
        ok: data.ok === true,
        detail: typeof data.detail === 'string' && data.detail.trim().length > 0
          ? data.detail.trim()
          : (data.ok === true ? '登录态有效' : '检测未通过'),
        ...(typeof data.proxy_name === 'string' && data.proxy_name.length > 0 ? { proxyName: data.proxy_name } : {}),
        ...(typeof data.took_ms === 'number' ? { tookMs: data.took_ms } : {}),
      }
    } catch (error) {
      return {
        ok: false,
        detail: error instanceof Error ? error.message : String(error),
      }
    }
  }

  /**
   * 导入 Cookie 并检测能否登录；检测不过则删掉并抛出说明原因的错误。
   *
   * @returns 后端账号 id
   */
  async importCookie(
    cookie: string,
    options: { authuser: number; label: string },
  ): Promise<{ id: number; detail: string }> {
    await this.ensureRunning()
    let proxyId: number | undefined
    if (this.options.proxy !== undefined) proxyId = await this.ensureProxy(this.options.proxy)
    const added = await this.adminCall('POST', 'cookies', {
      label: options.label,
      cookie,
      note: 'Added by dsh-llm-gateway',
      authuser: options.authuser,
      ...(proxyId === undefined ? {} : { proxy_id: proxyId }),
    })
    if (!Number.isInteger(added.id)) throw new Error('本地后端没有返回新账号的 id')
    const id = added.id as number
    let check: Record<string, unknown>
    try {
      check = await this.adminCall(
        'POST',
        `cookies/${id}/check`,
        undefined,
        `后端 ${ADMIN_TIMEOUT_MS / 1000} 秒内没检测完这个 Cookie：检测要由后端访问 gemini.google.com，多半是后端连不上 Google（需要代理时，在 gemini.env 里写 PROXY=）`,
      )
    } catch (error) {
      await this.adminCall('DELETE', `cookies/${id}`).catch(() => undefined)
      throw error
    }
    const detail = typeof check.detail === 'string' ? check.detail : ''
    if (check.ok !== true) {
      await this.adminCall('DELETE', `cookies/${id}`).catch(() => undefined)
      if (detail.startsWith('检测失败')) {
        throw new Error(`后端没能访问 gemini.google.com 来检测这个 Cookie（${detail}）。后端不读系统代理，请确认 gemini.env 里配置了 PROXY=（如 http://127.0.0.1:7897）后重试。`)
      }
      throw new Error(`这个 Cookie 无法登录 Gemini：${detail || '检测未通过'}`)
    }
    return { id, detail }
  }

  /** 删除后端里的 Cookie 账号（失败只告警，不阻塞网关侧删除）。 */
  async removeCookie(id: number): Promise<void> {
    try {
      await this.ensureRunning()
      await this.adminCall('DELETE', `cookies/${id}`)
    } catch (error) {
      this.log.warn?.(`[geminiweb] 删除后端账号 ${id} 失败：${String(error)}`)
    }
  }
}

// ─────────────────────────── Cookie 粘贴解析 ───────────────────────────

/** gemini.google.com 请求必带的登录 Cookie；缺 OSID 会被后端判回登录页。 */
export const GEMINI_WEB_REQUIRED_COOKIES = [
  'SID', 'HSID', 'SSID', 'APISID', 'SAPISID', '__Secure-1PSID', 'OSID',
] as const

const COOKIE_DOMAIN = /^\.?(gemini\.)?google\.com$/i
const COOKIE_NAME = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/

type Pair = [string, string]

function pairsFromHeader(text: string): Pair[] {
  const pairs: Pair[] = []
  for (const part of text.split(/;|\r?\n/)) {
    const piece = part.trim()
    const index = piece.indexOf('=')
    if (index > 0) pairs.push([piece.slice(0, index).trim(), piece.slice(index + 1).trim()])
  }
  return pairs
}

function pairsFromTable(text: string): Pair[] {
  const pairs: Pair[] = []
  for (const line of text.split(/\r?\n/)) {
    const cols = line.split('\t').map((c) => c.trim())
    const [name, value, domain] = cols
    if (cols.length < 3 || name === undefined || value === undefined || domain === undefined) continue
    if (!COOKIE_NAME.test(name) || value === '') continue
    if (COOKIE_DOMAIN.test(domain)) pairs.push([name, value])
  }
  return pairs
}

function pairsFromJson(text: string): Pair[] | undefined {
  let parsed: unknown
  try { parsed = JSON.parse(text) } catch { return undefined }
  if (Array.isArray(parsed)) {
    // Cookie-Editor 一类的导出：[{ name, value, domain }, …]
    return parsed
      .filter((c): c is { name: string; value: string; domain?: unknown } => (
        typeof c === 'object' && c !== null
        && typeof (c as { name?: unknown }).name === 'string'
        && typeof (c as { value?: unknown }).value === 'string'
        && (typeof (c as { domain?: unknown }).domain !== 'string'
          || COOKIE_DOMAIN.test((c as { domain: string }).domain))
      ))
      .map((c): Pair => [c.name, c.value])
  }
  if (typeof parsed === 'object' && parsed !== null) {
    const record = parsed as Record<string, unknown>
    if (typeof record.cookie === 'string') return pairsFromHeader(record.cookie)
    return Object.entries(record)
      .filter(([key, value]) => key !== 'authuser' && typeof value === 'string')
      .map(([key, value]): Pair => [key, value as string])
  }
  return undefined
}

/** 去掉外层引号与开头的 `cookie:` 标签（对 Cookie 与 JSON 里的 authuser 同样生效）。 */
function pasteText(input: string): string {
  const text = input.trim().replace(/^['"]|['"]$/g, '').trim()
  return text.replace(/^cookie\s*:\s*/i, '')
}

/**
 * 解析用户粘贴的内容为 `k=v; k=v` 形式的 Cookie 头，并校验必需项。
 *
 * 接受：Network 面板里的 `cookie` 请求头、DevTools Application 表格行、Cookie-Editor JSON。
 * 缺必需 Cookie 时抛出面向用户的说明。
 */
export function parseGeminiWebCookie(input: string): string {
  const text = pasteText(input)
  if (text === '') throw new Error('没有收到 Cookie：请粘贴 gemini.google.com 请求头里 cookie 一行的值')
  let pairs: Pair[] | undefined
  if (text.startsWith('{') || text.startsWith('[')) pairs = pairsFromJson(text)
  if (pairs === undefined && text.includes('\t')) pairs = pairsFromTable(text)
  if (pairs === undefined) pairs = pairsFromHeader(text)

  const cookies = new Map<string, string>()
  for (const [name, value] of pairs) {
    if (!COOKIE_NAME.test(name) || /[\x00-\x1f\x7f;]/.test(value) || value === '') continue
    if (!cookies.has(name)) cookies.set(name, value)
  }
  const missing = GEMINI_WEB_REQUIRED_COOKIES.filter((name) => !cookies.has(name))
  if (missing.length > 0) {
    throw new Error(
      `Cookie 不完整，缺少 ${missing.join('、')}。请在开发者工具 Network 面板里，`
      + '从发往 gemini.google.com 的请求的请求头复制 cookie 一行的完整值（不要从 Application 面板逐条复制）。',
    )
  }
  return [...cookies].map(([name, value]) => `${name}=${value}`).join('; ')
}

/** 账号索引：复制 Cookie 的同一窗口里 `/u/N/app` 的 N（0–9）；留空为 0。 */
export function parseGeminiWebAuthuser(value: unknown): number {
  if (value === undefined || value === null || value === '') return 0
  const text = typeof value === 'string' ? value.trim() : String(value)
  if (text === '') return 0
  const index = Number(text)
  if (!/^\d+$/.test(text) || !Number.isInteger(index) || index > 9) {
    throw new Error('账号索引须为 0–9 的整数：请填写复制 Cookie 的同一窗口中 /u/N/app 的 N；单账号会话可留空（0）')
  }
  return index
}

/**
 * 解析登录框里粘贴的内容：Cookie，以及（粘贴的是 JSON 对象且写了 `authuser` 时）账号索引。
 *
 * 登录框只有一行输入，所以多账号用户用 `{"cookie":"…","authuser":4}` 一次带上索引。
 */
export function parseGeminiWebSignIn(input: string): { cookie: string; authuser: number } {
  const cookie = parseGeminiWebCookie(input)
  let authuser = 0
  const text = pasteText(input)
  if (text.startsWith('{')) {
    try {
      const parsed = JSON.parse(text) as { authuser?: unknown }
      if (parsed.authuser !== undefined && parsed.authuser !== null) {
        authuser = parseGeminiWebAuthuser(
          typeof parsed.authuser === 'number' ? String(parsed.authuser) : parsed.authuser,
        )
      }
    } catch { /* 不是 JSON：按 0 */ }
  }
  return { cookie, authuser }
}
