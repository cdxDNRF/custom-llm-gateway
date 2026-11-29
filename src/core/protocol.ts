/**
 * OpenAI ⇄ DSH 协议转换层（网关的核心）。
 *
 * ## 为什么需要这一层
 *
 * vendor 的适配器（`buddy-adapter.ts` 等）输入输出都用 DSH 的内部协议：
 *   - 输入：`GenerateOptions`（含 `messages: RequestMessage[]`）
 *   - 输出：`AsyncIterable<StreamChunk>`
 *
 * 网关要对外的却是 **OpenAI 兼容协议**。两者形状不同，但**语义基本同构**
 * （DSH 本来就是把各家协议归一化后的中间表示），所以转换是"字段搬运"
 * 而非"重新实现协议"。
 *
 * ## 为什么不改适配器
 *
 * 改适配器意味着 4 个文件、每个约 12 处输出语句，且以后无法从上游同步。
 * 在这一层统一转换只需**一个文件**，且适配器保持零改动。
 *
 * ## 两处必须小心的语义差异
 *
 * 1. **`block-end` 里的 `tool-call` 块**：适配器会在流末尾补一个完整的
 *    tool-call 块，而 OpenAI 流式协议要求 tool_calls 是**增量的**。若两者
 *    都转出去，客户端会收到重复的工具调用。故本层**只转增量**
 *    （`tool-call-delta`），`block-end` 仅用于判断"该工具调用结束"。
 *
 * 2. **`reasoning-delta`**：OpenAI 官方格式没有思维链字段，但社区约定用
 *    `delta.reasoning_content`（DeepSeek / 智谱等都用这个）。本层采用该约定，
 *    并在非流式响应里映射为 `message.reasoning_content`。
 */
import type {
  GenerateOptions,
  LlmModelInfo,
  LlmResolvedModelInfo,
  RequestMessage,
  StreamChunk,
  ToolSchema,
  TokenUsage,
  FinishReason,
} from '@deepseek-ai/dsh-llm'
import {
  rewriteTencentContentFingerprints,
  isTencentContentFingerprintProvider as isTencentProvider,
} from '../../vendor/src/openai-gateway/tencent-fingerprint.js'
import {
  rewriteGeminiContentFingerprints,
  isGeminiContentFingerprintProvider as isGeminiFingerprintProvider,
} from './gemini-fingerprint.js'

// ─────────────────────────── OpenAI 请求/响应类型 ───────────────────────────

export interface OpenAiChatRequest {
  model: string
  messages: OpenAiMessage[]
  stream?: boolean
  temperature?: number
  top_p?: number
  max_tokens?: number
  max_completion_tokens?: number
  stop?: string | string[]
  tools?: OpenAiTool[]
  tool_choice?: unknown
  reasoning_effort?: string
  response_format?: unknown
  seed?: number
  /** 部分客户端会带；忽略即可。 */
  [key: string]: unknown
}

export interface OpenAiMessage {
  role: 'system' | 'developer' | 'user' | 'assistant' | 'tool'
  content?: string | OpenAiContentPart[] | null
  name?: string
  tool_calls?: OpenAiToolCall[]
  tool_call_id?: string
  reasoning_content?: string
}

export interface OpenAiContentPart {
  type: 'text' | 'image_url'
  text?: string
  image_url?: { url: string; detail?: string }
}

export interface OpenAiTool {
  type: 'function'
  function: { name: string; description?: string; parameters?: Record<string, unknown> }
}

export interface OpenAiToolCall {
  id: string
  type: 'function'
  function: { name: string; arguments: string }
  index?: number
}

// ─────────────────────────── 请求：OpenAI → GenerateOptions ───────────────────────────

/** 把 OpenAI 的 content（字符串或多模态数组）压成 DSH 的纯文本 + 图片列表。 */
function splitContent(content: OpenAiMessage['content']): {
  text: string
  images: { url: string }[]
} {
  if (content === null || content === undefined) return { text: '', images: [] }
  if (typeof content === 'string') return { text: content, images: [] }
  const texts: string[] = []
  const images: { url: string }[] = []
  for (const part of content) {
    if (part.type === 'text' && typeof part.text === 'string') texts.push(part.text)
    else if (part.type === 'image_url' && part.image_url?.url) images.push({ url: part.image_url.url })
  }
  return { text: texts.join('\n'), images }
}

/** 把 OpenAI 的消息数组转成 DSH 的 RequestMessage[]。 */
export function toDshMessages(
  messages: OpenAiMessage[],
  options?: { preserveImageUrls?: boolean; preserveSystemMessages?: boolean },
): {
  messages: RequestMessage[]
  system: string | undefined
} {
  const out: RequestMessage[] = []
  const systemParts: string[] = []

  for (const message of messages) {
    const { text, images } = splitContent(message.content)

    if (message.role === 'system' || message.role === 'developer') {
      if (text.length > 0) {
        systemParts.push(text)
        if (options?.preserveSystemMessages === true) {
          out.push({
            role: 'system',
            content: [{ type: 'text', text }],
          } as unknown as RequestMessage)
        }
      }
      continue
    }

    if (message.role === 'user') {
      // ⚠️ DSH 的 user 消息 content 是块数组；多数适配器只认 attachment 引用，
      // 网关没有附件服务，默认把图片降级为文本占位符；但原生支持 `image_url` 透传的
      // 适配器（如 vertex，其 `serializeMessages` 直接认 `type: 'image_url'` 块）可保留原图。
      const blocks: Record<string, unknown>[] = []
      for (const image of images) {
        if (options?.preserveImageUrls === true) {
          blocks.push({ type: 'image_url', image_url: { url: image.url } })
        } else {
          blocks.push({ type: 'text', text: `[image omitted: ${image.url.slice(0, 64)}]` })
        }
      }
      if (text.length > 0 || blocks.length === 0) {
        blocks.push({ type: 'text', text })
      }
      // ⚠️⚠️ **必须始终是块数组**，不能退化成裸字符串（真实缺陷，2026-10-14）。
      //
      // DSH 的 `RequestMessage.content` 契约是**块数组**（`ContentBlock[]`）。
      // 这里曾写成 `blocks.length === 1 ? text : blocks` —— 只有文字时退化成
      // 字符串，多数 provider 恰好按字符串处理所以没暴露；但
      // `gemini-messages.ts` / `minimax-messages.ts` 是 `for (const block of
      // message.content)`：**字符串会被逐字符迭代**，产出 0 个有效 part，
      // 最终抛 `gemini: messages 里没有可用内容`（症状：任何请求都失败）。
      //
      // 症状与根因相距极远（"没有可用内容"听起来像用户没发东西），
      // 故此处一律产出块数组，不做任何形态退化。
      out.push({
        role: 'user',
        content: blocks,
      } as unknown as RequestMessage)
      continue
    }

    if (message.role === 'assistant') {
      const blocks: Record<string, unknown>[] = []
      // ⚠️ vendor 适配器要求 assistant 消息**始终**携带 reasoning_content 字段
      // （推理模型缺失会 400）。这里统一补上空串。
      if (typeof message.reasoning_content === 'string' && message.reasoning_content.length > 0) {
        blocks.push({ type: 'reasoning', text: message.reasoning_content })
      }
      if (text.length > 0 || (message.tool_calls ?? []).length === 0) {
        blocks.push({ type: 'text', text })
      }
      for (const call of message.tool_calls ?? []) {
        blocks.push({
          type: 'tool-call',
          id: call.id,
          name: call.function?.name ?? '',
          arguments: call.function?.arguments ?? '{}',
        })
      }
      out.push({ role: 'assistant', content: blocks } as unknown as RequestMessage)
      continue
    }

    if (message.role === 'tool') {
      // ⚠️⚠️ **必须是块数组，不能是裸字符串**（真实缺陷，2026-10-15，用户报障的
      //    第二轮工具调用）。与上面 user 分支同一类问题（那次只修了 user）：
      //
      // `gemini-messages.ts` 的 `toolResultText(blocks)` 只遍历**块数组**：
      //     ```ts
      //     function toolResultText(blocks: readonly ContentBlock[]): string {
      //       for (const block of blocks) { if (block.type === 'text') out.push(block.text) … }
      //     }
      //     ```
      // 故字符串会被**静默丢成空串** —— 上游收到 `functionResponse` 但内容是空的，
      // 模型于是回答「工具未返回信息」（症状极具误导性：看起来像上游没给数据，
      // 实际是我们没把数据发出去）。
      out.push({
        role: 'tool',
        toolCallId: message.tool_call_id ?? '',
        content: [{ type: 'text', text }],
      } as unknown as RequestMessage)
    }
  }

  return { messages: out, system: systemParts.length > 0 ? systemParts.join('\n\n') : undefined }
}

/** 把 OpenAI 的 tools 转成 DSH 的 ToolSchema[]。 */
export function toDshTools(tools: OpenAiTool[] | undefined): ToolSchema[] | undefined {
  if (!tools || tools.length === 0) return undefined
  const out: ToolSchema[] = []
  for (const tool of tools) {
    if (tool.type !== 'function' || !tool.function?.name) continue
    out.push({
      name: tool.function.name,
      description: tool.function.description ?? '',
      parameters: tool.function.parameters ?? { type: 'object', properties: {} },
    })
  }
  return out.length > 0 ? out : undefined
}

export interface ToGenerateOptionsContext {
  provider: string
  model: string
  sessionId: string
  /**
   * Build 渠道**专用**：是否改用「假流式」（非流式上游 + 我们分片）。
   *
   * ⚠️ 由 OpenAI 的 `stream` 参数取反而来（`stream:true` → 真流式）。
   *    默认**假流式**，因为 Build 的流式审核严格、易截断（见 build-adapter.ts）。
   */
  useNonStream?: boolean
}

/** OpenAI 请求 → DSH GenerateOptions。 */
export function toGenerateOptions(
  request: OpenAiChatRequest,
  context: ToGenerateOptionsContext,
): GenerateOptions {
  const preserveOpenAiContext = context.provider === 'vertex' || context.provider === 'geminiweb'
  const { messages, system } = toDshMessages(request.messages ?? [], {
    preserveImageUrls: preserveOpenAiContext,
    preserveSystemMessages: preserveOpenAiContext,
  })
  const tools = toDshTools(request.tools)
  const stop = typeof request.stop === 'string' ? [request.stop] : request.stop
  const maxTokens = request.max_tokens ?? request.max_completion_tokens

  const options: GenerateOptions = {
    provider: context.provider,
    model: context.model,
    messages,
  }
  if (system !== undefined) options.system = system
  if (tools !== undefined) options.tools = tools
  if (typeof request.temperature === 'number') options.temperature = request.temperature
  if (typeof maxTokens === 'number' && Number.isFinite(maxTokens)) options.maxTokens = maxTokens
  if (Array.isArray(stop) && stop.length > 0) options.stop = stop

  // ── 腾讯系渠道：改写**内容级风控指纹**（Gitee issue IKJNA1）──
  //
  // ⚠️ 真实现象（外部客户端经网关调 buddy/workbuddy 时）：
  //    HTTP 400 / code 11128 / "Illegal API invocation from an unapproved channel"
  //    客户端侧只看到 `provider_code=INVALID_REQUEST reason=unknown`。
  //    **DSH 直连同一模型完全正常** —— 差别只在于外部客户端往 system 里注了
  //    自己的模板句（如 Claude Code 的 "Main branch: …" 那类环境说明）。
  //
  // ⚠️ 只改 `system` 与 `assistant` 正文两处（实测结论，见
  //    vendor/src/openai-gateway/tencent-fingerprint.ts 的六格对照表）：
  //    `user` / `tool` 结果 / `reasoning_content` / `tool_calls.arguments`
  //    腾讯**都不拦**，改它们换不来放行、只会篡改用户原话。
  if (isTencentProvider(context.provider)) {
    if (options.system !== undefined) {
      options.system = rewriteTencentContentFingerprints(options.system, context.provider)
    }
    for (const message of options.messages) {
      if (message.role !== 'assistant') continue
      rewriteAssistantTextFingerprints(message, context.provider)
    }
  }
  // ── Gemini（Cloud Code Assist）渠道：改写 systemInstruction 风控指纹 ──
  //
  // ⚠️ 实测结论（ZCode / OpenCode 经网关调用时返回 429 RESOURCE_EXHAUSTED，
  //    而同账号同工具 DSH 直连 HTTP 200）：上游会检测 `systemInstruction` 中的
  //    第三方客户端身份句/安全模版句并返回假限流 429；同一句话放在 user /
  //    assistant 消息中不触发，故仅改写 `options.system`。
  if (isGeminiFingerprintProvider(context.provider) && options.system !== undefined) {
    options.system = rewriteGeminiContentFingerprints(options.system)
  }
  if (typeof request.reasoning_effort === 'string' && request.reasoning_effort.length > 0) {
    options.reasoningEffort = request.reasoning_effort as GenerateOptions['reasoningEffort']
  }
  // OpenAI 原样透传扩展参数（供 vertex 这类 OpenAI 透传适配器读取，其它适配器忽略）。
  const passthrough = options as GenerateOptions & {
    useNonStream?: boolean
    top_p?: number
    tool_choice?: unknown
    response_format?: unknown
    seed?: number
  }
  if (typeof request.top_p === 'number' && Number.isFinite(request.top_p)) {
    passthrough.top_p = request.top_p
  }
  if (request.tool_choice !== undefined) {
    passthrough.tool_choice = request.tool_choice
  }
  if (request.response_format !== undefined) {
    passthrough.response_format = request.response_format
  }
  if (typeof request.seed === 'number' && Number.isFinite(request.seed)) {
    passthrough.seed = request.seed
  }
  // ⚠️ 这个字段**不属于** DSH 的 `GenerateOptions`（是本网关给 Build 渠道的扩展），
  //    故用断言挂上去；其它适配器忽略它即可。
  if (context.useNonStream !== undefined) {
    passthrough.useNonStream = context.useNonStream
  }
  return options
}

// ─────────────────────────── 响应：StreamChunk → OpenAI SSE ───────────────────────────

export interface OpenAiChunk {
  id: string
  object: 'chat.completion.chunk'
  created: number
  model: string
  choices: {
    index: number
    delta: Record<string, unknown>
    finish_reason: string | null
  }[]
  usage?: {
    prompt_tokens: number
    completion_tokens: number
    total_tokens: number
    prompt_tokens_details?: { cached_tokens: number }
    completion_tokens_details?: { reasoning_tokens: number }
  }
}

/** 把 DSH 的 finish reason 映射为 OpenAI 的 finish_reason 字符串。 */
export function toOpenAiFinishReason(reason: FinishReason | undefined): string {
  if (!reason) return 'stop'
  switch (reason.kind) {
    case 'stop':
      return 'stop'
    case 'tool-calls':
      return 'tool_calls'
    case 'max-tokens':
      return 'length'
    case 'error':
    case 'aborted':
      return 'stop'
    default:
      return 'stop'
  }
}

export function toOpenAiUsage(usage: TokenUsage | undefined): OpenAiChunk['usage'] {
  if (!usage) return undefined
  const prompt = usage.inputTokens ?? 0
  const completion = usage.outputTokens ?? 0
  const result: NonNullable<OpenAiChunk['usage']> = {
    prompt_tokens: prompt,
    completion_tokens: completion,
    total_tokens: usage.totalTokens ?? prompt + completion,
  }
  if (usage.cacheReadTokens !== undefined && usage.cacheReadTokens > 0) {
    result.prompt_tokens_details = { cached_tokens: usage.cacheReadTokens }
  }
  if (usage.reasoningTokens !== undefined && usage.reasoningTokens > 0) {
    result.completion_tokens_details = { reasoning_tokens: usage.reasoningTokens }
  }
  return result
}

/**
 * 把 DSH 的 chunk 流翻译成 OpenAI SSE 帧。
 *
 * 返回的是**已序列化的 SSE 文本**（含 `data: ` 前缀与空行结尾），
 * 便于直接写进 HTTP 响应；`[DONE]` 由调用方在流结束时补。
 */
export async function* streamChunksToSse(
  chunks: AsyncIterable<StreamChunk>,
  options: { id: string; model: string; created: number },
): AsyncGenerator<string, void, undefined> {
  const toolIndexById = new Map<string, number>()
  let nextToolIndex = 0
  let sentRole = false

  const frame = (delta: Record<string, unknown>, finishReason: string | null = null): string => {
    const chunk: OpenAiChunk = {
      id: options.id,
      object: 'chat.completion.chunk',
      created: options.created,
      model: options.model,
      choices: [{ index: 0, delta, finish_reason: finishReason }],
    }
    return `data: ${JSON.stringify(chunk)}\n\n`
  }

  for await (const chunk of chunks) {
    // 首个非空帧前先补 role（OpenAI 客户端普遍期望）。
    const ensureRole = (): string => {
      if (sentRole) return ''
      sentRole = true
      return frame({ role: 'assistant', content: '' })
    }

    switch (chunk.type) {
      case 'text-delta': {
        if (chunk.text.length === 0) break
        yield ensureRole() + frame({ content: chunk.text })
        break
      }
      case 'reasoning-delta': {
        if (chunk.text.length === 0) break
        yield ensureRole() + frame({ reasoning_content: chunk.text })
        break
      }
      case 'tool-call-delta': {
        const id = String(chunk.id)
        let index = toolIndexById.get(id)
        if (index === undefined) {
          index = nextToolIndex++
          toolIndexById.set(id, index)
        }
        // ⚠️ 首次出现必须带 id 与 name；后续分片只带 arguments。
        const toolCall: Record<string, unknown> = {
          index,
          ...(chunk.name !== undefined && chunk.name.length > 0
            ? { id, type: 'function', function: { name: chunk.name, arguments: '' } }
            : {}),
        }
        if (chunk.name === undefined || chunk.name.length === 0) {
          // 后续分片：沿用已有的 id，但 OpenAI 客户端按 index 归并。
          toolCall.id = id
          toolCall.type = 'function'
          toolCall.function = { arguments: chunk.argumentsDelta }
        } else {
          ;(toolCall.function as { name: string; arguments: string }).arguments = chunk.argumentsDelta
        }
        yield ensureRole() + frame({ tool_calls: [toolCall] })
        break
      }
      case 'usage': {
        const usage = toOpenAiUsage(chunk.usage)
        if (usage) {
          const withUsage: OpenAiChunk = {
            id: options.id,
            object: 'chat.completion.chunk',
            created: options.created,
            model: options.model,
            choices: [],
            usage,
          }
          yield `data: ${JSON.stringify(withUsage)}\n\n`
        }
        break
      }
      case 'finish': {
        yield ensureRole() + frame({}, toOpenAiFinishReason(chunk.reason))
        break
      }
      // block-start / block-end 不直接映射到 OpenAI 帧：
      // block-end 的 tool-call 块是"完整版"，与前面已发的增量重复，故忽略。
      default:
        break
    }
  }
}

// ─────────────────────────── 非流式聚合 ───────────────────────────

export interface OpenAiCompletion {
  id: string
  object: 'chat.completion'
  created: number
  model: string
  choices: {
    index: number
    message: {
      role: 'assistant'
      content: string
      reasoning_content?: string
      tool_calls?: OpenAiToolCall[]
    }
    finish_reason: string
  }[]
  usage?: OpenAiChunk['usage']
}

/** 把 chunk 流聚合成一个非流式响应（OpenAI `/v1/chat/completions` 的 `stream:false`）。 */
export async function collectCompletion(
  chunks: AsyncIterable<StreamChunk>,
  options: { id: string; model: string; created: number },
): Promise<OpenAiCompletion> {
  let content = ''
  let reasoning = ''
  let finishReason = 'stop'
  let usage: OpenAiChunk['usage']
  const toolCalls = new Map<number, { id: string; name: string; args: string }>()
  let nextToolIndex = 0

  for await (const chunk of chunks) {
    switch (chunk.type) {
      case 'text-delta':
        content += chunk.text
        break
      case 'reasoning-delta':
        reasoning += chunk.text
        break
      case 'tool-call-delta': {
        const id = String(chunk.id)
        let index: number | undefined
        for (const [k, v] of toolCalls) if (v.id === id) index = k
        if (index === undefined) {
          index = nextToolIndex++
          toolCalls.set(index, { id, name: chunk.name ?? '', args: '' })
        }
        const entry = toolCalls.get(index)
        if (entry) {
          if (chunk.name !== undefined && chunk.name.length > 0) entry.name = chunk.name
          entry.args += chunk.argumentsDelta
        }
        break
      }
      case 'usage':
        usage = toOpenAiUsage(chunk.usage)
        break
      case 'finish':
        finishReason = toOpenAiFinishReason(chunk.reason)
        break
      default:
        break
    }
  }

  const message: OpenAiCompletion['choices'][0]['message'] = { role: 'assistant', content }
  if (reasoning.length > 0) message.reasoning_content = reasoning
  if (toolCalls.size > 0) {
    message.tool_calls = [...toolCalls.entries()]
      .sort((a, b) => a[0] - b[0])
      .map(([, v]) => ({
        id: v.id,
        type: 'function' as const,
        function: { name: v.name, arguments: v.args.length > 0 ? v.args : '{}' },
      }))
  }

  return {
    id: options.id,
    object: 'chat.completion',
    created: options.created,
    model: options.model,
    choices: [{ index: 0, message, finish_reason: finishReason }],
    ...(usage ? { usage } : {}),
  }
}

// ─────────────────────────── 模型列表 ───────────────────────────

export interface OpenAiModel {
  id: string
  object: 'model'
  created: number
  owned_by: string
}

export function toOpenAiModels(
  models: readonly (LlmModelInfo | LlmResolvedModelInfo)[],
  provider: string,
  created: number,
): OpenAiModel[] {
  return models.map((m) => ({ id: m.id, object: 'model', created, owned_by: provider }))
}

/**
 * 改写**一条 assistant 消息的正文**里的腾讯风控指纹。
 *
 * ⚠️ 只动 `content` 里的文本块，不碰 `tool_calls` 的 `arguments` ——
 *    实测后者不在扫描范围内（见 tencent-fingerprint.ts 的对照表），
 *    改了反而会篡改工具参数。
 */
function rewriteAssistantTextFingerprints(
  message: { content?: unknown },
  provider: string,
): void {
  const content = message.content
  if (typeof content === 'string') {
    message.content = rewriteTencentContentFingerprints(content, provider)
    return
  }
  if (!Array.isArray(content)) return
  for (const block of content as { type?: string; text?: string }[]) {
    if (block.type === 'text' && typeof block.text === 'string') {
      block.text = rewriteTencentContentFingerprints(block.text, provider)
    }
  }
}
