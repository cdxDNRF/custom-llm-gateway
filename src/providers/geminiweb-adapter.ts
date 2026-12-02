/**
 * **Gemini Web 适配器**（通过本地 `gemini-web2api-go` 使用 `gemini.google.com` 网页版额度）。
 *
 * ## 与网关另外三条 Google 渠道的区别
 *
 * | 渠道 | 凭据 | 额度池 |
 * |---|---|---|
 * | `gemini`（Code Assist） | OAuth 登录 | Google Code Assist |
 * | `aistudio` | API Key | AI Studio 免费层 |
 * | `vertex` | GCP 服务账号 JSON | GCP 按项目计费 |
 * | **`geminiweb`**（本渠道） | **`gemini.google.com` Cookie** | **Gemini 网页版（Pro / Ultra）订阅额度** |
 *
 * ## 移植自 `BUKOWSKIREAL/magpie-gemini-web`（MIT）的关键适配
 *
 * 1. **思考档位映射**：上游无 `reasoning_effort` 参数，扩展思考通过独立模型名 `-thinking`
 *    与 `-thinking-medium` 提供。列表层把后缀模型折叠到基础模型并申报 `effortOptions`，
 *    请求层再按 `reasoningEffort` 自动路由到对应后缀模型。
 * 2. **引用标记清理（`CiteFilter`）**：网页版回复会夹带 `[cite_start]` / `[cite_end]` / `[cite: 1, 2]`
 *    标记，流式逐块剥离并暂存可能跨 chunk 截断的尾部，保证写入文件或对话正文干净。
 * 3. **长队列等待**：Gemini Web 服务端生成前可能排队数分钟（仅发心跳），首字超时设为
 *    570 秒、块间空闲超时设为 300 秒。
 */
import { LlmAdapter, LlmError } from '@deepseek-ai/dsh-llm'
import type { GenerateOptions, LlmModelInfo, LlmResolvedModelInfo, StreamChunk } from '@deepseek-ai/dsh-llm'
import { providerCatalogVisible, type AccountPool } from '../../vendor/src/account-pool.js'
import { consumeOpenAiSse, serializeMessages } from '../../vendor/src/openai-compat.js'
import { invalidateCatalogCache, isCatalogFreshFor } from '../../vendor/src/model-catalog.js'
import {
  classifyGeminiWebProxyFailure,
  explainGeminiWebProxyFailure,
  type GeminiWebBackend,
  type GeminiWebProxyRecovery,
} from './geminiweb-backend.js'

const PROVIDER_ID = 'geminiweb'
const THINKING_SUFFIX = '-thinking'
const MEDIUM_THINKING_SUFFIX = '-thinking-medium'
const MEDIA_SPECIAL = /(?:^|[-_])(image|music|canvas|video|research)(?:[-_]|$)/i
const LOW_EFFORTS = new Set(['none', 'minimal', 'low'])

const FIRST_TOKEN_TIMEOUT_MS = 570_000
const CHUNK_TIMEOUT_MS = 300_000
const MODEL_FETCH_TIMEOUT_MS = 15_000
const DEFAULT_CONTEXT_WINDOW = 1_048_576
const DEFAULT_MAX_TOKENS = 65_536

export interface GeminiWebModelEntry {
  readonly id: string
  readonly name: string
  readonly effortOptions?: readonly string[]
}

/** 兜底目录（后端尚未安装或尚无已登录账号时展示）。 */
export const GEMINI_WEB_FALLBACK_MODELS: readonly GeminiWebModelEntry[] = [
  { id: 'gemini-4-hydrogen', name: 'Gemini 4 Hydrogen', effortOptions: ['low', 'high'] },
  { id: 'gemini-4-carbon', name: 'Gemini 4 Carbon', effortOptions: ['low', 'high'] },
  { id: 'gemini-4-neon', name: 'Gemini 4 Neon', effortOptions: ['low', 'high'] },
  { id: 'gemini-4-argon', name: 'Gemini 4 Argon', effortOptions: ['low', 'medium', 'high'] },
  { id: 'gemini-3.6-flash', name: 'Gemini 3.6 Flash', effortOptions: ['low', 'high'] },
  { id: 'gemini-3.5-flash-lite', name: 'Gemini 3.5 Flash Lite' },
]

// ─────────────────────────── 引用标记流式清理（CiteFilter） ───────────────────────────

const CITE_MARKER = /[ \t]*\[cite:\s*\d+(?:\s*,\s*\d+)*\s*\]|\[cite_(?:start|end)\]/g
const CITE_PARTIAL
  = /[ \t]*(?:\[(?:c(?:i(?:t(?:e(?:_(?:s(?:t(?:a(?:r(?:t)?)?)?)?|e(?:n(?:d)?)?)?|:[\d,\s]*)?)?)?)?)?)?$/

/** 剥离完整 `[cite: ...]` / `[cite_start]` / `[cite_end]` 标记。 */
export function stripGeminiWebCites(text: string): string {
  return text.replace(CITE_MARKER, '')
}

/**
 * 流式引用过滤器：逐段吞入增量文本，剥离已完整闭合的引用标记，
 * 并将末尾可能是跨片截断前缀的片段暂存到下一段或 {@link flush} 时吐出。
 */
export class GeminiWebCiteFilter {
  private held = ''

  push(piece: string): string {
    const text = stripGeminiWebCites(this.held + piece)
    const tail = CITE_PARTIAL.exec(text)?.[0] ?? ''
    this.held = tail
    return text.slice(0, text.length - tail.length)
  }

  flush(): string {
    const rest = this.held
    this.held = ''
    return rest
  }
}

// ─────────────────────────── 模型折叠与思考档位解析 ───────────────────────────

/** 把后端 `/v1/models` 的原始 id 列表整理成折叠后的展示目录与全量可用集合。 */
export function buildGeminiWebCatalog(rawIds: readonly string[]): {
  entries: GeminiWebModelEntry[]
  allIds: ReadonlySet<string>
} {
  const seen = new Set<string>()
  const validIds: string[] = []
  for (const id of rawIds) {
    if (!id.startsWith('gemini-') || MEDIA_SPECIAL.test(id) || seen.has(id)) continue
    seen.add(id)
    validIds.push(id)
  }
  const allIds = new Set(validIds)
  const entries: GeminiWebModelEntry[] = []
  for (const id of validIds) {
    if (id.endsWith(THINKING_SUFFIX) && allIds.has(id.slice(0, -THINKING_SUFFIX.length))) continue
    if (id.endsWith(MEDIUM_THINKING_SUFFIX) && allIds.has(id.slice(0, -MEDIUM_THINKING_SUFFIX.length))) continue
    const isTwin = id.endsWith(THINKING_SUFFIX) || id.endsWith(MEDIUM_THINKING_SUFFIX)
    const hasMedium = !isTwin && allIds.has(id + MEDIUM_THINKING_SUFFIX)
    const hasHigh = !isTwin && allIds.has(id + THINKING_SUFFIX)
    const efforts: string[] = []
    if (hasMedium || hasHigh) {
      efforts.push('low')
      if (hasMedium) efforts.push('medium')
      if (hasHigh) efforts.push('high')
    }
    entries.push({
      id,
      name: id,
      ...(efforts.length > 0 ? { effortOptions: efforts } : {}),
    })
  }
  return { entries, allIds }
}

/** 按请求 `reasoningEffort` 与后端模型集合决定实际下发的上游模型名。 */
export function resolveGeminiWebModelId(
  model: string,
  effort: unknown,
  knownIds: ReadonlySet<string>,
): string {
  if (typeof effort !== 'string' || effort.length === 0 || LOW_EFFORTS.has(effort)) return model
  if (model.endsWith(THINKING_SUFFIX) || model.endsWith(MEDIUM_THINKING_SUFFIX)) return model
  if (effort === 'medium' && knownIds.has(model + MEDIUM_THINKING_SUFFIX)) {
    return model + MEDIUM_THINKING_SUFFIX
  }
  const high = model + THINKING_SUFFIX
  return knownIds.has(high) ? high : model
}

function normalizeToolChoice(raw: unknown): unknown {
  if (typeof raw !== 'object' || raw === null) return raw
  const record = raw as { type?: unknown; name?: unknown }
  if (record.type === 'auto') return 'auto'
  if (record.type === 'none') return 'none'
  if (record.type === 'any') return 'required'
  if (record.type === 'tool' && typeof record.name === 'string' && record.name.length > 0) {
    return { type: 'function', function: { name: record.name } }
  }
  return raw
}

function toBackendBody(options: GenerateOptions, targetModel: string): Record<string, unknown> {
  const source = options as unknown as Record<string, unknown>
  const messages = serializeMessages(options.messages as never)
  if (
    typeof options.system === 'string'
    && options.system.length > 0
    && !messages.some((m) => m.role === 'system')
  ) {
    messages.unshift({ role: 'system', content: options.system })
  }
  const body: Record<string, unknown> = {
    model: targetModel,
    stream: true,
    messages,
  }
  const tools = source.tools
  if (Array.isArray(tools) && tools.length > 0) {
    body.tools = tools.map((tool) => {
      const entry = tool as Record<string, unknown>
      if (entry.type === 'function' && typeof entry.function === 'object') return entry
      return {
        type: 'function',
        function: {
          name: entry.name,
          ...(entry.description === undefined ? {} : { description: entry.description }),
          ...(entry.parameters === undefined ? {} : { parameters: entry.parameters }),
        },
      }
    })
  }
  for (const key of ['temperature', 'top_p', 'max_tokens', 'stop', 'seed']) {
    const value = source[key]
    if (value !== undefined) body[key] = value
  }
  if (source['tool_choice'] !== undefined) body.tool_choice = normalizeToolChoice(source['tool_choice'])
  if (options.maxTokens !== undefined && body.max_tokens === undefined) body.max_tokens = options.maxTokens
  return body
}

export interface GeminiWebAdapterOptions {
  backend: GeminiWebBackend
  accountPool: AccountPool
  warn?: (message: string) => void
  fetcher?: typeof fetch
}

export class GeminiWebAdapter extends LlmAdapter {
  private remoteEntries: readonly GeminiWebModelEntry[] | undefined
  private remoteAllIds: ReadonlySet<string> = new Set()
  private catalogAt = 0

  constructor(private readonly options: GeminiWebAdapterOptions) {
    super()
  }

  private get fetchImpl(): typeof fetch {
    return this.options.fetcher ?? fetch
  }

  override providerInfo(provider: string): { id: string; name: string } {
    return { id: provider, name: 'Gemini Web' }
  }

  private currentEntries(): readonly GeminiWebModelEntry[] {
    return this.remoteEntries ?? GEMINI_WEB_FALLBACK_MODELS
  }

  /** 刷新远端模型列表（供「重拉」与登录后调用）。 */
  async refresh(): Promise<void> {
    this.catalogAt = 0
    invalidateCatalogCache(PROVIDER_ID)
    await this.ensureRemoteModels(true)
  }

  private async ensureRemoteModels(force = false): Promise<void> {
    if (!force && this.remoteEntries !== undefined && isCatalogFreshFor(PROVIDER_ID, this.catalogAt, Date.now())) {
      return
    }
    // 尚未安装后端且也没有已启用账号时，不主动下载二进制，避免仅浏览界面就触发大文件下载。
    if (!this.options.backend.isInstalled()) {
      const accounts = await this.options.accountPool.listAccounts(PROVIDER_ID)
      if (!accounts.some((a) => a.enabled)) return
    }
    try {
      await this.options.backend.ensureRunning()
      const { baseURL, apiKey } = this.options.backend.endpoint()
      const response = await this.fetchImpl(`${baseURL}/models`, {
        headers: { Authorization: `Bearer ${apiKey}`, Accept: 'application/json' },
        signal: AbortSignal.timeout(MODEL_FETCH_TIMEOUT_MS),
      })
      if (!response.ok) return
      const parsed = await response.json() as { data?: Array<{ id?: unknown }> }
      const rawIds = (Array.isArray(parsed.data) ? parsed.data : [])
        .map((item) => item?.id)
        .filter((id): id is string => typeof id === 'string')
      const { entries, allIds } = buildGeminiWebCatalog(rawIds)
      if (entries.length === 0) return
      this.remoteEntries = entries
      this.remoteAllIds = allIds
      this.catalogAt = Date.now()
    } catch (error) {
      this.options.warn?.(`[geminiweb] 获取后端模型目录失败，回退兜底列表：${String(error)}`)
    }
  }

  async listModels(_provider: string): Promise<readonly LlmModelInfo[]> {
    if (!await providerCatalogVisible(this.options.accountPool, PROVIDER_ID)) return []
    await this.ensureRemoteModels()
    return this.currentEntries().map((m): LlmModelInfo => ({
      provider: PROVIDER_ID,
      id: m.id,
      name: m.name,
      inputModalities: ['text', 'image'],
      ...(m.effortOptions === undefined ? {} : { effortOptions: m.effortOptions }),
    }))
  }

  /** 完整目录（不受黑名单过滤，必须同步）。 */
  listAllModels(): readonly { id: string; name: string; effortOptions?: readonly string[] }[] {
    return this.currentEntries().map((m) => ({
      id: m.id,
      name: m.name,
      ...(m.effortOptions === undefined ? {} : { effortOptions: m.effortOptions }),
    }))
  }

  async resolveModel(provider: string, model: string): Promise<LlmResolvedModelInfo> {
    await this.ensureRemoteModels()
    const entry = this.currentEntries().find((m) => m.id === model)
    return {
      provider,
      id: model,
      name: entry?.name ?? model,
      contextWindow: DEFAULT_CONTEXT_WINDOW,
      maxTokens: DEFAULT_MAX_TOKENS,
      inputModalities: ['text', 'image'],
      ...(entry?.effortOptions === undefined ? {} : { effortOptions: entry.effortOptions }),
    } as LlmResolvedModelInfo
  }

  async *stream(options: GenerateOptions): AsyncIterable<StreamChunk> {
    const accounts = await this.options.accountPool.listAccounts(PROVIDER_ID)
    if (!accounts.some((a) => a.enabled)) {
      throw new LlmError(
        'geminiweb: 没有已启用的账号 —— 请在控制台「Gemini Web」卡片点「+ 新建账号」并粘贴 gemini.google.com 的 Cookie。',
        'INVALID_REQUEST',
        { status: 401 },
      )
    }

    await this.options.backend.ensureRunning()
    await this.ensureRemoteModels()
    const { baseURL, apiKey } = this.options.backend.endpoint()
    const targetModel = resolveGeminiWebModelId(String(options.model), options.reasoningEffort, this.remoteAllIds)
    const body = toBackendBody(options, targetModel)

    const sendCompletion = async (): Promise<Response> => {
      try {
        return await this.fetchImpl(`${baseURL}/chat/completions`, {
          method: 'POST',
          headers: {
            'content-type': 'application/json',
            authorization: `Bearer ${apiKey}`,
          },
          body: JSON.stringify(body),
          ...(options.signal === undefined ? {} : { signal: options.signal }),
        })
      } catch (error) {
        const aborted = (error as { name?: string }).name === 'AbortError'
        throw new LlmError(
          aborted ? 'geminiweb: 请求已取消' : `geminiweb: 无法连接本地后端（${baseURL}）—— ${String(error)}`,
          'SERVER',
        )
      }
    }

    const extractErrorDetail = async (resp: Response): Promise<string> => {
      const raw = await resp.text().catch(() => '')
      let detail = raw.trim().slice(0, 300)
      try {
        const parsed = JSON.parse(raw) as { error?: { message?: unknown }; detail?: unknown }
        const msg = parsed.error?.message ?? parsed.detail
        if (typeof msg === 'string' && msg.trim().length > 0) detail = msg.trim()
      } catch { /* 非 JSON */ }
      return detail
    }

    let response = await sendCompletion()
    let detail = response.ok ? '' : await extractErrorDetail(response)

    if (!response.ok) {
      const kind = classifyGeminiWebProxyFailure(detail)
      if (kind !== null) {
        const backendAny = this.options.backend as Partial<GeminiWebBackend>
        let recovery: Partial<GeminiWebProxyRecovery> = {}
        if (kind === 'unavailable' && typeof backendAny.recoverCooledProxies === 'function') {
          try {
            recovery = await backendAny.recoverCooledProxies()
          } catch (error) {
            recovery = {
              action: 'error',
              origin: this.options.backend.endpoint().origin,
              message: (error instanceof Error ? error.message : String(error)).slice(0, 300),
            }
          }
          if (recovery.action === 'reset') {
            this.options.warn?.(
              `[geminiweb] 代理池处于熔断冷却，已自动重置熔断（ids=${(recovery.ids ?? []).join(',') || 'none'}）并重试一次`,
            )
            response = await sendCompletion()
            if (response.ok) {
              backendAny.noteProxyHealthy?.(this.options.backend.endpoint().origin)
            } else {
              detail = await extractErrorDetail(response)
              const retryKind = classifyGeminiWebProxyFailure(detail)
              if (retryKind !== null) {
                const retryRecovery: Partial<GeminiWebProxyRecovery> = retryKind === 'dial'
                  ? { action: 'retried', origin: this.options.backend.endpoint().origin }
                  : {
                      action: 'held',
                      origin: this.options.backend.endpoint().origin,
                      ...(recovery.backoffMs === undefined ? {} : { backoffMs: recovery.backoffMs }),
                    }
                const message = `geminiweb: ${explainGeminiWebProxyFailure(retryKind, detail, retryRecovery)}`
                this.options.warn?.(message)
                throw new LlmError(message, 'SERVER', { status: 502 })
              }
            }
          }
        }
        if (!response.ok) {
          const message = `geminiweb: ${explainGeminiWebProxyFailure(kind, detail, recovery)}`
          this.options.warn?.(message)
          throw new LlmError(message, 'SERVER', { status: response.status >= 500 ? response.status : 502 })
        }
      }
    } else {
      (this.options.backend as Partial<GeminiWebBackend>).noteProxyHealthy?.(this.options.backend.endpoint().origin)
    }

    if (!response.ok) {
      if (response.status === 401) {
        const message = `geminiweb: Cookie 登录态可能已失效（HTTP 401）—— ${detail}。请重新从无痕窗口复制 Cookie 导入。`
        this.options.warn?.(message)
        throw new LlmError(message, 'FORBIDDEN', { status: 401 })
      }
      throw new LlmError(
        `geminiweb: HTTP ${response.status} — ${detail}`,
        response.status === 429 ? 'QUOTA_EXCEEDED' : response.status >= 500 ? 'SERVER' : 'INVALID_REQUEST',
        { status: response.status },
      )
    }

    const textCite = new GeminiWebCiteFilter()
    const reasoningCite = new GeminiWebCiteFilter()
    let textBlockIndex = 0
    let reasoningBlockIndex = 1
    let sawFinish = false

    for await (const chunk of consumeOpenAiSse(
      response,
      { ...(options.signal === undefined ? {} : { signal: options.signal }) },
      {
        label: PROVIDER_ID,
        firstTokenTimeoutMs: FIRST_TOKEN_TIMEOUT_MS,
        chunkTimeoutMs: CHUNK_TIMEOUT_MS,
        ...(options.maxTokens === undefined ? {} : { maxTokens: options.maxTokens }),
      },
    )) {
      if (chunk.type === 'text-delta') {
        textBlockIndex = chunk.index
        const cleaned = textCite.push(chunk.text)
        if (cleaned.length > 0) yield { ...chunk, text: cleaned }
        continue
      }
      if (chunk.type === 'reasoning-delta') {
        reasoningBlockIndex = chunk.index
        const cleaned = reasoningCite.push(chunk.text)
        if (cleaned.length > 0) yield { ...chunk, text: cleaned }
        continue
      }
      if (chunk.type === 'finish') {
        const restReasoning = reasoningCite.flush()
        if (restReasoning.length > 0) {
          yield { type: 'reasoning-delta', index: reasoningBlockIndex, text: restReasoning }
        }
        const restText = textCite.flush()
        if (restText.length > 0) {
          yield { type: 'text-delta', index: textBlockIndex, text: restText }
        }
        sawFinish = true
        yield chunk
        continue
      }
      yield chunk
    }

    if (!sawFinish) {
      const restReasoning = reasoningCite.flush()
      if (restReasoning.length > 0) {
        yield { type: 'reasoning-delta', index: reasoningBlockIndex, text: restReasoning }
      }
      const restText = textCite.flush()
      if (restText.length > 0) {
        yield { type: 'text-delta', index: textBlockIndex, text: restText }
      }
    }
  }
}
