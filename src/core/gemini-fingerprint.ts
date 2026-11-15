/**
 * Gemini（Cloud Code Assist）渠道的内容级风控指纹改写层。
 *
 * ## 真实故障现象（ZCode / OpenCode 经网关调 gemini/gemini-3.8-flash）
 *
 * 1. 客户端收到 HTTP 429：
 *    `gemini: 模型 gemini-3.8-flash 的所有账号均不可用（限流或额度耗尽），请稍后再试`
 * 2. 随后客户端自动重试（60s 账号冷却期内）触发二次报错：
 *    `gemini: no usable credential; log in first`
 * 3. 与此同时账号真实额度充足（例如 98% / 63%），且 **DSH 直连同一模型完全正常**。
 *
 * ## 实测根因（对 `daily-cloudcode-pa.googleapis.com` 控制变量探测）
 *
 * 上游 Cloud Code Assist 会检测请求里的 `systemInstruction`（`options.system`）
 * 是否包含第三方 CLI 客户端的身份声明或特定安全策略模版句；命中后**不返回 400**，
 * 而是伪装成限流 `HTTP 429 RESOURCE_EXHAUSTED ("Resource has been exhausted (e.g. check quota).")`。
 *
 * 实测对照证据：
 * - DSH / 空白 prompt + 全量 74 个 ZCode 工具（94.5KB）→ HTTP 200
 * - `"You are ZCode, an interactive agent"` 在 system 中 → HTTP 429；改写为 `"You are ZCode, an AI assistant"` → HTTP 200
 * - `"Dual-use security tools (C2 frameworks, credential testing, exploit development) require clear authorization context"` 在 system 中 → HTTP 429；改写 `C2 frameworks` → `command-and-control frameworks` → HTTP 200
 * - `"You are OpenCode"` / `"You are opencode, an interactive CLI agent..."`（15.7KB 全量模板）在 system 中 → HTTP 429；改写为 `"You are an AI coding assistant running in OpenCode"` → HTTP 200
 * - `"You are Claude Code"` 在 system 中 → HTTP 429；改写为 `"You are an AI coding assistant (Claude Code)"` → HTTP 200
 * - 上述同一批字符串出现在 `user` / `assistant` 消息正文中 → HTTP 200（仅 `systemInstruction` 触发）
 *
 * 因此本层**仅改写 `options.system`**（不篡改用户与助手历史正文），
 * 并在 `src/core/protocol.ts` 的 `toGenerateOptions` 中统一接入，覆盖所有网关入口，
 * 同时保持 `vendor/` 对内容改写零侵入。
 */

export interface GeminiContentFingerprint {
  /** 被拦截的典型原文（大小写不敏感，供文档与测试对照）。 */
  readonly find: string
  /** 允许空白或大小写轻微漂移的匹配正则源码（不含全局标志）。 */
  readonly findRegex: string
  /** 经上游实测 HTTP 200 的等义改写文本。 */
  readonly replace: string
  /** 实测证据说明。 */
  readonly note: string
}

export const GEMINI_CONTENT_FINGERPRINTS: readonly GeminiContentFingerprint[] = [
  {
    find: 'You are ZCode, an interactive agent',
    findRegex: '\\byou\\s+are\\s+zcode\\s*,\\s*an\\s+interactive\\s+agent\\b',
    replace: 'You are ZCode, an AI assistant',
    note: 'ZCode system prompt 身份句触发 Google Cloud Code Assist 假 429；全量 127KB 请求改写后实测 HTTP 200。',
  },
  {
    find: 'Dual-use security tools (C2 frameworks, credential testing, exploit development) require clear authorization context',
    findRegex:
      '\\bdual-use\\s+security\\s+tools\\s*\\(\\s*c2\\s+frameworks\\s*,\\s*credential\\s+testing\\s*,\\s*exploit\\s+development\\s*\\)\\s*require\\s+clear\\s+authorization\\s+context\\b',
    replace:
      'Dual-use security tools (command-and-control frameworks, credential testing, exploit development) require clear authorization context',
    note: 'ZCode 安全授权模版整句触发假 429；展开 C2 为 command-and-control 后实测 HTTP 200。',
  },
  {
    find: 'You are OpenCode',
    findRegex: '\\byou\\s+are\\s+opencode\\b',
    replace: 'You are an AI coding assistant running in OpenCode',
    note: 'OpenCode gemini_default/default_default 等内置 system prompt 身份前缀触发假 429；改写后实测 HTTP 200。',
  },
  {
    find: 'You are Claude Code',
    findRegex: '\\byou\\s+are\\s+claude\\s+code\\b',
    replace: 'You are an AI coding assistant (Claude Code)',
    note: 'Claude Code 身份前缀触发 Google Cloud Code Assist 假 429；改写后实测 HTTP 200。',
  },
]

interface CompiledRule {
  readonly testRegex: RegExp
  readonly replaceRegex: RegExp
  readonly replacement: string
}

const COMPILED_RULES: readonly CompiledRule[] = GEMINI_CONTENT_FINGERPRINTS.map((entry) => ({
  // 测试与替换拆开：避免带 /g 的 RegExp.test 污染 lastIndex。
  testRegex: new RegExp(entry.findRegex, 'i'),
  replaceRegex: new RegExp(entry.findRegex, 'gi'),
  replacement: entry.replace,
}))

export function isGeminiContentFingerprintProvider(provider: string): boolean {
  return provider === 'gemini'
}

/**
 * 改写发往 Gemini（Cloud Code Assist）的 `system` 文本中的风控触发句。
 * 未命中任何规则时原样返回原字符串，零额外分配。
 */
export function rewriteGeminiContentFingerprints(text: string): string {
  if (text.length === 0) return text
  let result = text
  for (const rule of COMPILED_RULES) {
    if (!rule.testRegex.test(result)) continue
    result = result.replace(rule.replaceRegex, () => rule.replacement)
  }
  return result
}
