#!/usr/bin/env bash
# 项目自检：抓「文档与代码脱节」这类只在长期才暴露的问题。
#
# 为什么需要它：README 里的供应商表、端口、模型数量是**手写的**，
# 每次同步 vendor / 加渠道都会悄悄过期（实测过：表里只有 4 家、实际 18 家）。
# 这些错误不会让程序崩，只会让下一个接手的人按错的信息操作。
#
# 用法：bash scripts/selfcheck.sh        （退出码 0 = 全通过）
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
FAIL=0
ok()   { echo "   ✓ $1"; }
bad()  { echo "   ✗ $1" >&2; FAIL=$((FAIL+1)); }

echo "① package.json 脚本指向的文件是否存在…"
node -e '
  const p = require("./package.json"), fs = require("fs")
  const bad = []
  for (const [name, cmd] of Object.entries(p.scripts ?? {})) {
    for (const m of String(cmd).matchAll(/(?:^|\s)((?:src|scripts|web)\/[\w./-]+)/g)) {
      if (!fs.existsSync(m[1])) bad.push(`${name} → ${m[1]}`)
    }
  }
  if (bad.length) { console.error("     " + bad.join("\n     ")); process.exit(1) }
' && ok "所有脚本引用的路径都存在" || bad "有脚本指向不存在的文件"

echo "② provider 端口表与 catalog 是否一一对应…"
node -e '
  const s = require("fs").readFileSync("src/providers/catalog.ts", "utf8")
  const ids = [...s.matchAll(/\{\s*id:\s*[\x27"]([a-z]+)[\x27"]/g)].map((m) => m[1])
  const ports = [...s.matchAll(/defaultPort:\s*(\d+)/g)].map((m) => Number(m[1]))
  if (ids.length === 0) { console.error("     catalog 里没解析到任何 provider"); process.exit(1) }
  if (ids.length !== ports.length) { console.error(`     id ${ids.length} 个 vs 端口 ${ports.length} 个`); process.exit(1) }
  const dup = ports.filter((p, i) => ports.indexOf(p) !== i)
  if (dup.length) { console.error("     端口重复: " + dup.join(", ")); process.exit(1) }
  console.log(`     ${ids.length} 家，端口唯一`)
' && ok "catalog 端口表一致" || bad "catalog 端口表不一致"

echo "③ README 的供应商表格是否覆盖全部 catalog 条目…"
node -e '
  const fs = require("fs")
  const s = fs.readFileSync("src/providers/catalog.ts", "utf8")
  const md = fs.readFileSync("README.md", "utf8")
  const ids = [...new Set([...s.matchAll(/\{\s*id:\s*[\x27"]([a-z]+)[\x27"]/g)].map((m) => m[1]))]
  const missing = ids.filter((id) => !md.includes("`" + id + "`"))
  if (missing.length) { console.error("     README 未列出: " + missing.join(", ")); process.exit(1) }
  console.log(`     README 覆盖 ${ids.length} 家`)
' && ok "README 供应商表完整" || bad "README 漏了供应商"

echo "④ README 引用的 docs 与脚本是否存在…"
MISS=0
while read -r f; do [ -f "$f" ] || { echo "     缺 $f" >&2; MISS=1; }; done < <(grep -oE '(docs|scripts)/[a-zA-Z0-9_.-]+\.(md|sh|bat)' README.md | sort -u)
[ "$MISS" -eq 0 ] && ok "README 的引用都存在" || bad "README 有失效引用"

echo "⑤ 类型检查…"
if bash scripts/typecheck.sh >/dev/null 2>&1; then ok "类型检查通过"; else bad "类型检查失败（跑 bash scripts/typecheck.sh 看详情）"; fi

echo "⑥ vendor 本地补丁是否仍然适用…"
PATCHFAIL=0
for p in vendor-patches/*.patch; do
  [ -f "$p" ] || continue
  if git apply --check --reverse "$p" 2>/dev/null; then :
  elif git apply --check "$p" 2>/dev/null; then :
  else echo "     $(basename "$p") 既不能正向也不能反向应用" >&2; PATCHFAIL=1; fi
done
[ "$PATCHFAIL" -eq 0 ] && ok "补丁全部可用（含已应用的）" || bad "有补丁失效 —— 下次同步 vendor 会丢失修复"

echo "⑦ 本机自有修复是否仍在（同步 vendor 后最容易被覆盖的就是这一层）…"
node -e '
  const fs = require("fs")
  // 每一项 = 【修复来历, 文件, 必须存在的标记】
  // ⚠️ 加新项时**必须写进这里**，否则下次 sync-vendor 覆盖掉也没人知道。
  const checks = [
    // 腾讯风控指纹：6 条。上游陆续吸收了 5 条，计费头那条至今仍是我们独有。
    // ⚠️ 2026-11-06 变更：指纹补丁已退役（上游 a5b3cd1 覆盖全部 7 条），
    // 故这几条现在校验的是「上游自带是否还在」—— 上游若把某条删掉，这里会先报。
    ["678ebf7 计费头指纹",      "vendor/src/openai-gateway/tencent-fingerprint.ts", "x-anthropic-billing-header"],
    ["1106 DSH @路径句（新）",   "vendor/src/openai-gateway/tencent-fingerprint.ts", "Tokens prefixed with @ are paths the user explicitly referenced"],
    ["eca0b0c ZCode 指纹",      "vendor/src/openai-gateway/tencent-fingerprint.ts", "Main branch (you will usually use this for PRs)"],
    ["e348519 Claude 身份句",   "vendor/src/openai-gateway/tencent-fingerprint.ts", "official CLI for Claude"],
    ["92dd6ef Claude 反馈句",   "vendor/src/openai-gateway/tencent-fingerprint.ts", "To give feedback, users should report the issue at"],
    ["757ed70 DSH 身份句",      "vendor/src/openai-gateway/tencent-fingerprint.ts", "You are an AI agent powered by DeepSeek Harness"],
    ["92dd6ef DSH Web 面",      "vendor/src/openai-gateway/tencent-fingerprint.ts", "whose URL the runtime context names"],
    // ⚠️ 2026-11-15：gemini 的「动态目录三处」（modelsProvider / allowedModels /
    //    needsHeadroom）已**故意回退**——那套方案会周期探测、烧配额并自打限流。
    //    现在 vendor 与上游逐字一致，不再需要这三项守卫。
    //
    // 取而代之：**工具 schema 的 `array.items` 补全**。上游 Gemini 对工具 schema
    // 校验严格，`{type:'array'}` 不带 `items` 会 400（ZCode/OpenCode 的
    // `constraints` 参数就是这样）。这条是本机必保的修复。
    ["array items 补全",        "vendor/src/gemini.ts",         "out.items ="],
    ["gemini-4-hydrogen-sonar 模型条目", "vendor/src/gemini.ts", "GEMINI_UPSTREAM_4_HYDROGEN_SONAR = \x27gemini-4-hydrogen-sonar\x27"],
    ["gemini-3-flash 模型条目", "vendor/src/gemini.ts",         "GEMINI_UPSTREAM_3_FLASH = \x27gemini-3-flash\x27"],
    ["gemini-2.5-pro 模型条目", "vendor/src/gemini.ts",         "GEMINI_UPSTREAM_2_5_PRO = \x27gemini-2.5-pro\x27"],
    ["gemini 验证链接提取",     "vendor/src/gemini-credits.ts", "export function extractGeminiValidationUrl"],
    ["gemini 推理验证透传",     "vendor/src/gemini-adapter.ts", "extractGeminiValidationUrl("],
    // 原生搜索的几处接线（这些在 src/ 里，rsync 不碰 vendor 之外的，但仍登记防手滑）
    ["2287eb7 工具名排除",      "src/core/native-search.ts", "toolsearch"],
    ["6346c26 服务端搜索工具",  "src/core/anthropic.ts",     "web_search"],
    ["54d3ba3 断开中止",        "src/core/server.ts",        "client disconnected"],
    ["df004fe remoteMeta 重置", "src/core/provider-common.ts", "target.remoteMeta = new Map()"],
    // 插件热修（不在本仓库，但同步/升级插件后最易丢）
    ["插件 billing-header 热修", "PLUGIN:lib/openai-gateway/tencent-fingerprint.js", "x-anthropic-billing-header"],
  ]
  const PLUGIN = process.env.HOME + "/.dsh/profiles/web/node_modules/dsh-providers-hub/"
  const missing = []
  for (const [name, file, marker] of checks) {
    const path = file.startsWith("PLUGIN:") ? PLUGIN + file.slice(7) : file
    let text
    try { text = fs.readFileSync(path, "utf8") } catch { missing.push(`${name}（文件不存在: ${file}）`); continue }
    // ⚠️⚠️ **不能只判 includes**：指纹串在文档注释里也出现（实测：删掉 `find:` 行后
    //    注释里还剩 2 处，includes 仍为 true ⇒ 该判据对「规则被删」是瞎的）。
    //    故判据是「**作为代码行**出现」：`find:` / 赋值 / 调用，而不是注释里的提及。
    //    做法：去掉 // 注释行后再找。
    const code = text.split("\n").filter((l) => {
      const t = l.trim()
      return !t.startsWith("//") && !t.startsWith("*") && !t.startsWith("/*")
    }).join("\n")
    if (!code.includes(marker)) {
      const inCommentsOnly = text.includes(marker)
      missing.push(`${name}（${file} 的**代码**里找不到 ${JSON.stringify(marker.slice(0,40))}${inCommentsOnly ? "；只剩注释里的提及" : ""}）`)
    }
  }
  if (missing.length) { console.error("     丢失:"); for (const m of missing) console.error("       - " + m); process.exit(1) }
  console.log(`     ${checks.length} 项全部在位`)
' && ok "本机自有修复完整" || bad "有本机修复丢失 —— 跑 scripts/sync-vendor.sh 会重放补丁；插件热修见 .hotfix-backup/README.md"

echo "⑧ Vertex 渠道行为回归（原位 system / 空流降级重试 / 参数与目录元数据）…"
node --import tsx/esm --input-type=module -e '
  import assert from "node:assert/strict"
  import { generateKeyPairSync } from "node:crypto"
  import { toGenerateOptions } from "./src/core/protocol.ts"
  import { VertexAdapter } from "./src/providers/vertex-adapter.ts"
  import { VERTEX_DEFAULT_MODELS } from "./src/providers/vertex-transport.ts"

  const origFetch = globalThis.fetch

  const { privateKey } = generateKeyPairSync("rsa", {
    modulusLength: 2048,
    privateKeyEncoding: { type: "pkcs8", format: "pem" },
    publicKeyEncoding: { type: "spki", format: "pem" },
  })
  const cred = {
    project_id: "test-proj",
    client_email: "svc@test-proj.iam.gserviceaccount.com",
    private_key: privateKey,
  }
  const warns = []
  const captured = []
  let chatCalls = 0
  let scenario = "retry-then-ok"

  const sseResponse = (frames) => new Response(frames.join(""), {
    status: 200,
    headers: { "content-type": "text/event-stream" },
  })

  globalThis.fetch = async (url, init) => {
    const target = String(url)
    if (target.includes("oauth2.googleapis.com/token")) {
      return new Response(JSON.stringify({ access_token: "mock-token", expires_in: 3600 }), {
        status: 200,
        headers: { "content-type": "application/json" },
      })
    }
    captured.push(JSON.parse(String(init.body)))
    chatCalls += 1
    if (scenario === "retry-then-ok" && chatCalls === 1) {
      return sseResponse([
        "data: " + JSON.stringify({ choices: [{ delta: {}, finish_reason: "stop" }], usage: { prompt_tokens: 12, completion_tokens: 0 } }) + "\n\n",
        "data: [DONE]\n\n",
      ])
    }
    if (scenario === "always-empty") {
      return sseResponse([
        "data: " + JSON.stringify({ choices: [{ delta: {}, finish_reason: "stop" }] }) + "\n\n",
        "data: [DONE]\n\n",
      ])
    }
    return sseResponse([
      "data: " + JSON.stringify({ choices: [{ delta: { role: "assistant", content: "Retried OK" } }] }) + "\n\n",
      "data: " + JSON.stringify({ choices: [{ delta: {}, finish_reason: "stop" }], usage: { prompt_tokens: 15, completion_tokens: 2 } }) + "\n\n",
      "data: [DONE]\n\n",
    ])
  }

  const adapter = new VertexAdapter({
    resolveAccount: async () => ({ accountId: "acct-1", credential: cred }),
    warn: (m) => warns.push(m),
  })

  const runStream = async (opts) => {
    let text = ""
    for await (const chunk of adapter.stream(opts)) {
      if (chunk.type === "text-delta") text += chunk.text
    }
    return text
  }

  // Case 1: SillyTavern 原位 system + image_url + xhigh/top_p/tool_choice/response_format/seed + 200 空流降级重试
  const stOpts = toGenerateOptions({
    model: "gemini-4-hydrogen",
    stream: true,
    top_p: 0.98,
    max_completion_tokens: 128000,
    tool_choice: { type: "any" },
    response_format: { type: "json_object" },
    seed: 42,
    reasoning_effort: "xhigh",
    messages: [
      { role: "system", content: "Main" },
      { role: "user", content: [{ type: "image_url", image_url: { url: "https://example.com/a.png" } }, { type: "text", text: "Look" }] },
      { role: "system", content: "Mid" },
      { role: "assistant", content: "Hi" },
      { role: "system", content: "Depth0" },
    ],
  }, { provider: "vertex", model: "gemini-4-hydrogen", sessionId: "test-1" })

  const reply1 = await runStream(stOpts)
  assert.equal(reply1, "Retried OK")
  assert.equal(captured.length, 2)
  assert.equal(warns.length, 1)

  const req1 = captured[0]
  assert.deepEqual(req1.messages.map((m) => m.role), ["system", "user", "system", "assistant", "system"])
  assert.equal(req1.messages[0].content, "Main")
  assert.equal(req1.messages[2].content, "Mid")
  assert.equal(req1.messages[4].content, "Depth0")
  assert.equal(req1.messages[1].content[0].type, "image_url")
  assert.equal(req1.messages[1].content[0].image_url.url, "https://example.com/a.png")
  assert.equal(req1.max_tokens, 65536)
  assert.equal(req1.reasoning_effort, "max")
  assert.equal(req1.top_p, 0.98)
  assert.equal(req1.tool_choice, "required")
  assert.deepEqual(req1.response_format, { type: "json_object" })
  assert.equal(req1.seed, 42)

  const req2 = captured[1]
  assert.deepEqual(req2.messages.map((m) => m.role), ["user", "user", "user", "assistant", "user"])
  assert.equal(req2.messages[0].content, "Main")
  assert.equal(req2.messages[2].content, "Mid")
  assert.equal(req2.messages[4].content, "Depth0")

  // Case 2: 直接传 options.system 兜底 + high + 非法 effort 剥离
  captured.length = 0
  chatCalls = 0
  scenario = "ok"
  await runStream({
    provider: "vertex",
    model: "gemini-3.5-flash",
    system: "Direct sys",
    messages: [{ role: "user", content: [{ type: "text", text: "ping" }] }],
    reasoningEffort: "high",
  })
  assert.equal(captured[0].messages[0].role, "system")
  assert.equal(captured[0].messages[0].content, "Direct sys")
  assert.equal(captured[0].reasoning_effort, "high")

  captured.length = 0
  await runStream({
    provider: "vertex",
    model: "gemini-3.5-flash",
    messages: [{ role: "user", content: [{ type: "text", text: "ping" }] }],
    reasoningEffort: "none",
  })
  assert.equal("reasoning_effort" in captured[0], false)

  // Case 3: 降级重试后仍空流必须抛 EMPTY_RESPONSE
  scenario = "always-empty"
  captured.length = 0
  await assert.rejects(
    () => runStream({
      provider: "vertex",
      model: "gemini-3.5-flash",
      system: "Sys",
      messages: [{ role: "user", content: [{ type: "text", text: "ping" }] }],
    }),
    (err) => err && err.code === "EMPTY_RESPONSE",
  )
  assert.equal(captured.length, 2)

  // Case 4: listModels / listAllModels 元数据与 gemini-4-neon 同步
  const listed = await adapter.listModels("vertex")
  const all = adapter.listAllModels()
  assert.ok(listed.length > 0 && listed.every((m) => m.contextWindow > 0 && m.maxTokens > 0 && Array.isArray(m.inputModalities)))
  assert.ok(all.length === listed.length && all.every((m) => m.contextWindow > 0 && m.maxTokens > 0))
  const neonListed = listed.find((m) => m.id === "gemini-4-neon")
  const neonAll = all.find((m) => m.id === "gemini-4-neon")
  assert.ok(neonListed && Array.isArray(neonListed.effortOptions) && neonListed.effortOptions.length > 0)
  assert.ok(neonAll && Array.isArray(neonAll.effortOptions) && neonAll.effortOptions.length > 0)
  assert.ok(VERTEX_DEFAULT_MODELS.includes("gemini-4-neon"))
  globalThis.fetch = origFetch
' && ok "Vertex 渠道行为回归测试通过" || bad "Vertex 渠道行为回归测试失败"

echo "⑨ Gemini VALIDATION_REQUIRED 验证链接提取与非缓存/不误判冷却回归…"
node --import tsx/esm --input-type=module -e '
  import assert from "node:assert/strict"
  import { credentialRef } from "@deepseek-ai/dsh-credentials"
  import { GeminiAdapter } from "./vendor/src/gemini-adapter.ts"
  import {
    clearGeminiCreditCache,
    extractGeminiValidationUrl,
    fetchGeminiCreditBalance,
  } from "./vendor/src/gemini-credits.ts"
  import { GEMINI, geminiFallbackEntries, geminiModelSpec } from "./vendor/src/gemini.ts"

  assert.ok(geminiFallbackEntries().some((m) => m.id === "gemini-4-hydrogen-sonar"))
  const h4Spec = geminiModelSpec("gemini-4-hydrogen-sonar", "high")
  assert.equal(h4Spec.upstream, "gemini-4-hydrogen-sonar")
  assert.equal(h4Spec.thinkingBudget, 10_000)
  const h4Tiered = geminiModelSpec("gemini-4-hydrogen-sonar", "tiered")
  assert.equal(h4Tiered.upstream, "gemini-4-hydrogen-sonar")
  assert.equal(h4Tiered.thinkingBudget, -1)

  const sample403 = JSON.stringify({
    error: {
      code: 403,
      message: "Verify your account to continue.",
      status: "PERMISSION_DENIED",
      details: [
        {
          "@type": "type.googleapis.com/google.rpc.ErrorInfo",
          reason: "VALIDATION_REQUIRED",
          metadata: {
            validation_url: "https://accounts.google.com/v3/signin/continue?plt=TEST123",
            validation_url_link_text: "Verify your account",
          },
        },
        {
          "@type": "type.googleapis.com/google.rpc.Help",
          links: [
            { description: "Learn more", url: "https://support.google.com/accounts?p=al_alert" },
            { description: "Verify your account", url: "https://accounts.google.com/fallback" },
          ],
        },
      ],
    },
  })

  assert.deepEqual(extractGeminiValidationUrl(sample403), {
    url: "https://accounts.google.com/v3/signin/continue?plt=TEST123",
    linkText: "Verify your account",
  })

  // 拒绝非 http/https 伪协议
  assert.equal(
    extractGeminiValidationUrl(JSON.stringify({
      error: { details: [{ metadata: { validation_url: "javascript:alert(1)" } }] },
    })),
    undefined,
  )

  // loadCodeAssist ineligibleTiers 兜底
  const lcaOnly = JSON.stringify({
    ineligibleTiers: [{
      reasonCode: "VALIDATION_REQUIRED",
      validationUrl: "https://accounts.google.com/v3/signin/continue?plt=LCA456",
      validationUrlLinkText: "Verify your account",
    }],
  })
  assert.equal(extractGeminiValidationUrl(lcaOnly)?.url, "https://accounts.google.com/v3/signin/continue?plt=LCA456")

  // fetchGeminiCreditBalance 命中 VALIDATION_REQUIRED 不应写入 60s 缓存
  clearGeminiCreditCache()
  let quotaCalls = 0
  const cred = { access_token: "tok-val", cloudaicompanionProject: "aicode-consumers" }
  const mockFetcher = async (url) => {
    const u = String(url)
    if (u.includes("retrieveUserQuotaSummary")) {
      quotaCalls += 1
      if (quotaCalls === 1) return new Response(sample403, { status: 403 })
      return new Response(JSON.stringify({
        groups: [{
          buckets: [{
            bucketId: "gemini-5h",
            window: "5h",
            resetTime: "2030-01-01T00:00:00Z",
            remainingFraction: 0.9,
          }],
        }],
      }), { status: 200 })
    }
    return new Response("{}", { status: 200 })
  }

  const first = await fetchGeminiCreditBalance(cred, GEMINI, { fetcher: mockFetcher })
  assert.equal(first.balance, null)
  assert.equal(first.validationUrl, "https://accounts.google.com/v3/signin/continue?plt=TEST123")
  assert.match(first.error ?? "", /VALIDATION_REQUIRED/)

  const second = await fetchGeminiCreditBalance(cred, GEMINI, { fetcher: mockFetcher })
  assert.equal(quotaCalls, 2)
  assert.ok(second.balance !== null && second.balance.total === 90)

  // GeminiAdapter 单账号 403 VALIDATION_REQUIRED：必须抛 FORBIDDEN 并保留完整 URL，且不标限流冷却
  let markedCooldown = false
  const fakePool = {
    async findAccountIdByCredential() { return "acct-1" },
    async updateModelRateLimit() { markedCooldown = true },
    async getAvailableAccount() { return null },
  }
  const adapter = new GeminiAdapter({
    credentialRef: credentialRef("GEMINI_TEST"),
    resolveCredential: async () => cred,
    refresh: async () => {},
    accountPool: fakePool,
    project: "aicode-consumers",
    fetchImpl: async () => new Response(sample403, { status: 403 }),
  })
  await assert.rejects(
    async () => {
      for await (const _ of adapter.stream({
        provider: "gemini",
        model: "gemini-3.8-flash",
        messages: [{ role: "user", content: [{ type: "text", text: "hi" }] }],
      })) { /* noop */ }
    },
    (err) => err
      && err.code === "FORBIDDEN"
      && String(err.message).includes("https://accounts.google.com/v3/signin/continue?plt=TEST123"),
  )
  assert.equal(markedCooldown, false)
' && ok "Gemini 验证链接与不误判冷却回归测试通过" || bad "Gemini 验证链接与不误判冷却回归测试失败"

echo "⑩ refreshModels 重拉目录回归（buddy / codearts / officeace 不退化且可重拉）…"
node --import tsx/esm --input-type=module -e '
  import assert from "node:assert/strict"
  import { credentialRef } from "@deepseek-ai/dsh-credentials"
  import { BuddyAdapter } from "./vendor/src/buddy-adapter.ts"
  import { CodeArtsAdapter } from "./vendor/src/llm-adapter.ts"
  import { OfficeAceAdapter } from "./vendor/src/officeace-adapter.ts"
  import { CODEBUDDY } from "./vendor/src/product.ts"
  import { setCatalogCacheEnabledForTest } from "./vendor/src/model-catalog-cache.ts"
  import { refreshModels } from "./src/core/provider-common.ts"

  setCatalogCacheEnabledForTest(false)

  // 1) BuddyAdapter: TTL 内点「重拉」不能退化成 16 个静态兜底模型，且必须同步到上游新增模型；
  //    拉取失败时必须保留上一次完整目录，且处于失败冷却中点「重拉」也能立即重试。
  let buddyPhase = "initial"
  const buddyCred = { access_token: "tok-buddy", uid: "u1" }
  const buddy = new BuddyAdapter({
    credentialRef: credentialRef("BUDDY_TEST"),
    resolveCredential: async () => buddyCred,
    refresh: async () => {},
    product: CODEBUDDY,
    fetchRemoteModels: async () => {
      if (buddyPhase === "initial") {
        return [{ id: "glm-5.3", name: "GLM-5.3", contextWindow: 1_000_000, supportsImages: true, agentReferenced: true }]
      }
      if (buddyPhase === "updated") {
        return [
          { id: "glm-5.3", name: "GLM-5.3", contextWindow: 1_000_000, supportsImages: true, agentReferenced: true },
          { id: "glm-5.4", name: "GLM-5.4", contextWindow: 1_000_000, maxOutputTokens: 32_768, supportsImages: true, agentReferenced: true },
        ]
      }
      if (buddyPhase === "fail") {
        return []
      }
      return [
        { id: "glm-5.3", name: "GLM-5.3", contextWindow: 1_000_000, supportsImages: true, agentReferenced: true },
        { id: "glm-5.4", name: "GLM-5.4", contextWindow: 1_000_000, maxOutputTokens: 32_768, supportsImages: true, agentReferenced: true },
        { id: "glm-5.5", name: "GLM-5.5", contextWindow: 1_000_000, supportsImages: true, agentReferenced: true },
      ]
    },
  })

  const b1 = await buddy.listModels("buddy")
  assert.ok(b1.some((m) => m.id === "glm-5.3"))
  assert.equal(b1.some((m) => m.id === "glm-5.4"), false)

  buddyPhase = "updated"
  const r2 = await refreshModels(buddy, "buddy")
  assert.equal(r2.count, b1.length + 1)
  assert.ok(buddy.listAllModels().some((m) => m.id === "glm-5.4"))

  buddyPhase = "fail"
  const r3 = await refreshModels(buddy, "buddy")
  assert.equal(r3.count, r2.count)
  assert.ok(buddy.listAllModels().some((m) => m.id === "glm-5.4"))

  // 刚失败（正处于 30s catalogGate 冷却）时手动重拉仍应立即生效
  buddyPhase = "recovered"
  const r4 = await refreshModels(buddy, "buddy")
  assert.equal(r4.count, r2.count + 1)
  assert.ok(buddy.listAllModels().some((m) => m.id === "glm-5.5"))

  // 2) CodeArtsAdapter: 同款 remoteComplete && isCatalogFreshFor 形态不能在重拉后退化
  let codeartsUpdated = false
  const codearts = new CodeArtsAdapter({
    credentialRef: credentialRef("CODEARTS_TEST"),
    resolveCredential: async () => ({ accessKey: "ak", secretKey: "sk", region: "cn" }),
    refresh: async () => {},
    fetchRemoteModels: async () => (
      codeartsUpdated
        ? [{ id: "deepseek-v4.1-flash", name: "DeepSeek-V4.1-Flash" }, { id: "new-codearts-model", name: "New" }]
        : [{ id: "deepseek-v4.1-flash", name: "DeepSeek-V4.1-Flash" }]
    ),
  })
  const c1 = await codearts.listModels("codearts")
  assert.equal(c1.some((m) => m.id === "new-codearts-model"), false)
  codeartsUpdated = true
  await refreshModels(codearts, "codearts")
  assert.ok(codearts.listAllModels().some((m) => m.id === "new-codearts-model"))

  // 3) OfficeAceAdapter: 无 refresh() 的 isCatalogFreshFor 适配器重拉必须真正重新探测
  let probeCalls = 0
  const origFetch = globalThis.fetch
  globalThis.fetch = async (url) => {
    const u = String(url)
    if (u.includes("/v2/models")) {
      probeCalls += 1
      return new Response("{}", { status: 200 })
    }
    return new Response("{}", { status: 200 })
  }
  try {
    const officeace = new OfficeAceAdapter({
      credentialProvider: async () => ({ access_token: "oa-tok", expires_at: Date.now() + 3_600_000 }),
      refresh: async () => {},
    })
    await officeace.listModels("officeace")
    assert.equal(probeCalls, 1)
    await refreshModels(officeace, "officeace")
    assert.equal(probeCalls, 2)
  } finally {
    globalThis.fetch = origFetch
  }
' && ok "refreshModels 重拉目录回归测试通过" || bad "refreshModels 重拉目录回归测试失败"

echo "⑪ Gemini Web 渠道回归（Cookie 校验 / CiteFilter 流式去引用 / 思考档位折叠与路由）…"
node --import tsx/esm --input-type=module -e '
  import assert from "node:assert/strict"
  import http from "node:http"
  import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs"
  import { tmpdir } from "node:os"
  import path from "node:path"
  import {
    GeminiWebBackend,
    classifyGeminiWebProxyFailure,
    explainGeminiWebProxyFailure,
    parseGeminiWebCookie,
    parseGeminiWebSignIn,
    GEMINI_WEB_PINS,
  } from "./src/providers/geminiweb-backend.ts"
  import {
    GeminiWebAdapter,
    GeminiWebCiteFilter,
    buildGeminiWebCatalog,
    resolveGeminiWebModelId,
  } from "./src/providers/geminiweb-adapter.ts"

  // 1) Cookie 解析与 OSID 必填校验
  const fullCookie = "SID=a; HSID=b; SSID=c; APISID=d; SAPISID=e; __Secure-1PSID=f; OSID=g"
  const signedIn = parseGeminiWebSignIn(JSON.stringify({ cookie: fullCookie, authuser: 4 }))
  assert.equal(signedIn.authuser, 4)
  assert.ok(signedIn.cookie.includes("OSID=g"))
  assert.throws(() => parseGeminiWebCookie("SID=a; HSID=b; SSID=c; APISID=d; SAPISID=e; __Secure-1PSID=f"), /OSID/)
  assert.ok(GEMINI_WEB_PINS["win32-x64"]?.sha256.length === 64)

  // 2) 模型折叠（-thinking / -thinking-medium）与档位选择映射
  const catalog = buildGeminiWebCatalog([
    "gemini-4-hydrogen",
    "gemini-4-hydrogen-thinking",
    "gemini-4-argon",
    "gemini-4-argon-thinking-medium",
    "gemini-4-argon-thinking",
    "gemini-3.5-flash-lite",
    "gemini-2.5-flash-image",
  ])
  assert.deepEqual(catalog.entries.map((e) => e.id), [
    "gemini-4-hydrogen",
    "gemini-4-argon",
    "gemini-3.5-flash-lite",
  ])
  assert.deepEqual(catalog.entries[0].effortOptions, ["low", "high"])
  assert.deepEqual(catalog.entries[1].effortOptions, ["low", "medium", "high"])
  assert.equal(resolveGeminiWebModelId("gemini-4-hydrogen", "high", catalog.allIds), "gemini-4-hydrogen-thinking")
  assert.equal(resolveGeminiWebModelId("gemini-4-hydrogen", "low", catalog.allIds), "gemini-4-hydrogen")
  assert.equal(resolveGeminiWebModelId("gemini-4-argon", "medium", catalog.allIds), "gemini-4-argon-thinking-medium")

  // 3) CiteFilter 跨 chunk 剥离 [cite_start] 与 [cite: 1, 2]
  const filter = new GeminiWebCiteFilter()
  const out = filter.push("Hello [cite_st") + filter.push("art]world [ci") + filter.push("te: 1, 2]!") + filter.flush()
  assert.equal(out, "Hello world!")

  // 4) GeminiWebAdapter listModels / stream / cite 清理与 reasoningEffort 映射回归
  let capturedBody = null
  const mockBackend = {
    isInstalled: () => true,
    ensureRunning: async () => {},
    endpoint: () => ({ origin: "http://127.0.0.1:8083", baseURL: "http://127.0.0.1:8083/v1", apiKey: "gw_test", adminToken: "adm" }),
  }
  const fakePool = {
    async listAccounts() { return [{ id: "acc-1", provider: "geminiweb", enabled: true }] },
    disabledModelsFor() { return undefined },
    providerClosedFor() { return false },
  }
  const adapter = new GeminiWebAdapter({
    backend: mockBackend,
    accountPool: fakePool,
    fetcher: async (url, init) => {
      if (String(url).endsWith("/models")) {
        return new Response(JSON.stringify({
          data: [
            { id: "gemini-4-hydrogen" },
            { id: "gemini-4-hydrogen-thinking" },
            { id: "gemini-3.6-flash" },
          ],
        }), { status: 200, headers: { "content-type": "application/json" } })
      }
      capturedBody = JSON.parse(String(init.body))
      const sse = [
        "data: " + JSON.stringify({ choices: [{ index: 0, delta: { role: "assistant", reasoning_content: "Think [cite: 1]" } }] }) + "\n\n",
        "data: " + JSON.stringify({ choices: [{ index: 0, delta: { content: "Answer [ci" } }] }) + "\n\n",
        "data: " + JSON.stringify({ choices: [{ index: 0, delta: { content: "te: 2] ok" }, finish_reason: "stop" }] }) + "\n\n",
        "data: [DONE]\n\n",
      ].join("")
      return new Response(sse, { status: 200, headers: { "content-type": "text/event-stream" } })
    },
  })

  const listed = await adapter.listModels("geminiweb")
  assert.deepEqual(listed.map((m) => m.id), ["gemini-4-hydrogen", "gemini-3.6-flash"])
  let text = ""
  let reasoning = ""
  for await (const c of adapter.stream({
    provider: "geminiweb",
    model: "gemini-4-hydrogen",
    reasoningEffort: "high",
    messages: [{ role: "user", content: [{ type: "text", text: "hi" }] }],
  })) {
    if (c.type === "text-delta") text += c.text
    if (c.type === "reasoning-delta") reasoning += c.text
  }
  assert.equal(capturedBody.model, "gemini-4-hydrogen-thinking")
  assert.equal(text, "Answer ok")
  assert.equal(reasoning, "Think")

  // 5) GeminiWebBackend.checkCookie / listProxies 管理检测回归（本地 mock 后端）
  const mockDir = mkdtempSync(path.join(tmpdir(), "gw-check-"))
  let checkFailMode = false
  const srv = http.createServer((req, res) => {
    if (req.url === "/v1/models") {
      res.writeHead(200, { "content-type": "application/json" })
      res.end(JSON.stringify({ data: [] }))
      return
    }
    if (req.url === "/admin/api/proxies") {
      res.writeHead(200, { "content-type": "application/json" })
      res.end(JSON.stringify({ items: [{ id: 1, name: "dsh-llm-gateway", url: "http://127.0.0.1:7897", enabled: true, fail_count: 0 }] }))
      return
    }
    if (req.url === "/admin/api/cookies/2/check" && req.method === "POST") {
      res.writeHead(200, { "content-type": "application/json" })
      res.end(JSON.stringify(checkFailMode
        ? { ok: false, detail: "Cookie 已过期（401）", took_ms: 120 }
        : { ok: true, detail: "登录态有效", proxy_name: "dsh-llm-gateway", took_ms: 210 }))
      return
    }
    res.writeHead(404).end()
  })
  await new Promise((r) => srv.listen(0, "127.0.0.1", r))
  const port = srv.address().port
  try {
    mkdirSync(path.join(mockDir, "bin"), { recursive: true })
    writeFileSync(path.join(mockDir, "bin", process.platform === "win32" ? "gemini-web2api-go.exe" : "gemini-web2api-go"), "stub")
    writeFileSync(path.join(mockDir, "config.json"), JSON.stringify({ host: "127.0.0.1", port }))
    writeFileSync(path.join(mockDir, "secrets.json"), JSON.stringify({ apiKey: "gw_test", adminToken: "adm_test" }))
    const backend = new GeminiWebBackend({ dataDir: mockDir })
    const proxies = await backend.listProxies()
    assert.equal(proxies.length, 1)
    const okRes = await backend.checkCookie(2)
    assert.equal(okRes.ok, true)
    assert.equal(okRes.detail, "登录态有效")
    assert.equal(okRes.proxyName, "dsh-llm-gateway")
    checkFailMode = true
    const badRes = await backend.checkCookie(2)
    assert.equal(badRes.ok, false)
    assert.match(badRes.detail, /过期/)
  } finally {
    await new Promise((r) => srv.close(r))
    rmSync(mockDir, { recursive: true, force: true })
  }

  // 6) 代理熔断自动解封一次 + 防死循环退避回归（移植自 magpie-gemini-web 5b155dd）
  assert.equal(classifyGeminiWebProxyFailure("proxy_unavailable: all proxies in cooldown"), "unavailable")
  assert.equal(classifyGeminiWebProxyFailure("upstream error: proxyconnect tcp: dial tcp 127.0.0.1:7897: connect: connection refused"), "dial")
  assert.equal(classifyGeminiWebProxyFailure("unauthorized"), null)
  assert.match(explainGeminiWebProxyFailure("dial", "dial tcp 127.0.0.1:7897: connection refused", { action: "retried" }), /127\.0\.0\.1:7897.*拒绝连接/)

  const pDir = mkdtempSync(path.join(tmpdir(), "gw-proxy-rec-"))
  let resetCalls = 0
  let failCount = 3
  let chatCalls = 0
  const pSrv = http.createServer((req, res) => {
    if (req.url === "/v1/models") {
      res.writeHead(200, { "content-type": "application/json" })
      res.end(JSON.stringify({ data: [{ id: "gemini-4-hydrogen" }] }))
      return
    }
    if (req.url === "/admin/api/proxies") {
      res.writeHead(200, { "content-type": "application/json" })
      res.end(JSON.stringify({ items: [{ id: 1, name: "dsh-llm-gateway", url: "http://127.0.0.1:7897", enabled: true, fail_count: failCount }] }))
      return
    }
    if (req.url === "/admin/api/proxies/1/reset" && req.method === "POST") {
      resetCalls += 1
      failCount = 0
      res.writeHead(200, { "content-type": "application/json" })
      res.end(JSON.stringify({ ok: true }))
      return
    }
    if (req.url === "/v1/chat/completions") {
      chatCalls += 1
      if (chatCalls === 1) {
        res.writeHead(502, { "content-type": "application/json" })
        res.end(JSON.stringify({ error: { message: "proxy_unavailable" } }))
        return
      }
      res.writeHead(200, { "content-type": "text/event-stream" })
      res.end("data: " + JSON.stringify({ choices: [{ index: 0, delta: { content: "recovered" }, finish_reason: "stop" }] }) + "\n\ndata: [DONE]\n\n")
      return
    }
    res.writeHead(404).end()
  })
  await new Promise((r) => pSrv.listen(0, "127.0.0.1", r))
  const pPort = pSrv.address().port
  try {
    mkdirSync(path.join(pDir, "bin"), { recursive: true })
    writeFileSync(path.join(pDir, "bin", process.platform === "win32" ? "gemini-web2api-go.exe" : "gemini-web2api-go"), "stub")
    writeFileSync(path.join(pDir, "config.json"), JSON.stringify({ host: "127.0.0.1", port: pPort }))
    writeFileSync(path.join(pDir, "secrets.json"), JSON.stringify({ apiKey: "gw_test", adminToken: "adm_test" }))
    const pBackend = new GeminiWebBackend({ dataDir: pDir })
    const pAdapter = new GeminiWebAdapter({ backend: pBackend, accountPool: fakePool })
    let outText = ""
    for await (const c of pAdapter.stream({
      provider: "geminiweb",
      model: "gemini-4-hydrogen",
      messages: [{ role: "user", content: [{ type: "text", text: "hi" }] }],
    })) {
      if (c.type === "text-delta") outText += c.text
    }
    assert.equal(outText, "recovered")
    assert.equal(resetCalls, 1)
    assert.equal(chatCalls, 2)
    // 成功后 hold 已清除：若再次熔断可再次立即解封
    failCount = 2
    const secondLift = await pBackend.recoverCooledProxies()
    assert.equal(secondLift.action, "reset")
    assert.equal(resetCalls, 2)
    // 未成功前的保护期内，相同熔断指纹返回 held（不重复刷 reset）
    failCount = 2
    const heldLift = await pBackend.recoverCooledProxies()
    assert.equal(heldLift.action, "held")
    assert.equal(resetCalls, 2)
  } finally {
    await new Promise((r) => pSrv.close(r))
    rmSync(pDir, { recursive: true, force: true })
  }
' && ok "Gemini Web 渠道回归测试通过" || bad "Gemini Web 渠道回归测试失败"

echo "⑫ 豆包 / Today / TodayIntl 新渠道接入回归测试"
node --import tsx/esm -e '
  import assert from "node:assert/strict"
  import { mkdtempSync, rmSync } from "node:fs"
  import { tmpdir } from "node:os"
  import { join } from "node:path"
  import { PROVIDER_CATALOG } from "./src/providers/catalog.ts"
  import { createDoubaoProvider, createTodayProvider } from "./src/providers/extended.ts"
  import { TODAY, TODAY_INTL } from "./vendor/src/today-product.ts"
  import { setCatalogCacheEnabledForTest } from "./vendor/src/model-catalog-cache.ts"
  import { loadDoubaoBdmsSdk, verifyDoubaoBdmsSdkSource, signDoubaoBogus } from "./vendor/src/doubao-bdms.ts"

  setCatalogCacheEnabledForTest(false)

  const ids = new Map(PROVIDER_CATALOG.map((p) => [p.id, p]))
  assert.equal(ids.get("doubao")?.defaultPort, 3921)
  assert.equal(ids.get("today")?.defaultPort, 3922)
  assert.equal(ids.get("todayintl")?.defaultPort, 3923)

  verifyDoubaoBdmsSdkSource(loadDoubaoBdmsSdk())
  const sig = await signDoubaoBogus()
  assert.equal(typeof sig, "string")
  assert.ok(sig.length > 0, "bdms a_bogus 签名不应为空")

  const dir = mkdtempSync(join(tmpdir(), "dsh-gw-new3-"))
  const origFetch = globalThis.fetch
  globalThis.fetch = async () => new Response(JSON.stringify({ code: 0, data: {} }), {
    status: 200,
    headers: { "content-type": "application/json" },
  })
  const doubao = await createDoubaoProvider(dir, "error")
  const today = await createTodayProvider(TODAY, dir, "error")
  const todayintl = await createTodayProvider(TODAY_INTL, dir, "error")
  try {
    assert.equal(doubao.capabilities.dailyCheckin, true)
    assert.equal(doubao.capabilities.balance, true)
    assert.equal(today.capabilities.dailyCheckin, false)
    assert.equal(todayintl.capabilities.balance, true)

    const noCookie = await doubao.submitLogin?.({ value: "invalid_cookie_without_eq" })
    assert.equal(noCookie?.ok, false)
    const noSid = await doubao.submitLogin?.({ value: "ttwid=abc123" })
    assert.equal(noSid?.ok, false)

    const ok1 = await doubao.submitLogin?.({ value: "cookie: sessionid=sid_test_001; ttwid=t1" })
    assert.equal(ok1?.ok, true)
    const st1 = await doubao.listAccounts()
    assert.equal(st1.length, 1)

    // 同一 sessionid 再导入应覆盖原卡而非新建第二张卡
    const ok2 = await doubao.submitLogin?.({ value: "curl '\''https://www.doubao.com/api'\'' -H '\''cookie: sessionid=sid_test_001; ttwid=t2'\''" })
    assert.equal(ok2?.ok, true)
    const st2 = await doubao.listAccounts()
    assert.equal(st2.length, 1)

    const tl = await today.startLogin()
    const til = await todayintl.startLogin()
    assert.ok(tl.input?.placeholder.includes("todayai.cn"))
    assert.ok(til.input?.placeholder.includes("today.ai"))
    assert.equal((await today.submitLogin?.({ value: "" }))?.ok, false)
    assert.equal((await todayintl.submitLogin?.({ value: "" }))?.ok, false)

    assert.ok(Array.isArray(await doubao.listModelsWithState()))
    assert.ok(Array.isArray(await today.listModelsWithState()))
    assert.ok(Array.isArray(await todayintl.listModelsWithState()))
  } finally {
    globalThis.fetch = origFetch
    await Promise.all([doubao.dispose(), today.dispose(), todayintl.dispose()])
    rmSync(dir, { recursive: true, force: true })
  }
' && ok "豆包 / Today / TodayIntl 新渠道回归测试通过" || bad "豆包 / Today / TodayIntl 新渠道回归测试失败"

echo
if [ "$FAIL" -eq 0 ]; then echo "✅ 自检全通过"; else echo "❌ $FAIL 项失败"; fi
exit "$FAIL"
