#!/usr/bin/env bash
# 从上游同步 vendor/（= 跟上插件作者的更新）。
#
# 背景（用户问的正是这个）：
#   网关的模型来自两条路 ——
#     ① 远端目录（登录后向官方拉，永远是最新的）
#     ② vendor/src/*-product.ts 里的**静态兜底表**（编译期快照，会过时）
#   远端目录是主体；静态表只负责「远端拉不到时兜底」以及**白名单校正**
#   （buddy/workbuddy 会用静态表过滤远端返回的别名/内部模型）。
#   所以静态表过时会导致：上游新增的模型被过滤掉、或列出早已下线的模型。
#   同步方式 = 更新 vendor/。
#
# 用法：
#   bash scripts/sync-vendor.sh              # 同步源码 + 重建
#   bash scripts/sync-vendor.sh --check      # 只看有没有更新，不动文件
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$HERE"
REPO="https://gitee.com/iJetLi/deepseek-harness-codearts.git"
CHECK_ONLY="${1:-}"

echo "── 同步 vendor/（上游：dsh-codearts-auth）──"
echo

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "① 拉取上游…"
if ! git clone --depth 1 "$REPO" "$TMP/codearts" >/dev/null 2>&1; then
  echo "   ✗ 克隆失败（网络？）。请检查网络后重试。" >&2
  exit 1
fi
UPSTREAM_HEAD=$(git -C "$TMP/codearts" rev-parse --short HEAD)
echo "   上游 HEAD: $UPSTREAM_HEAD"

# 记录我们同步的来源，便于日后核对
STAMP="$HERE/vendor/.upstream-revision"
LOCAL_HEAD="(未记录)"
[ -f "$STAMP" ] && LOCAL_HEAD=$(cat "$STAMP")
echo "   本地已同步: $LOCAL_HEAD"

echo
echo "② 差异摘要"
DIFF_COUNT=$(diff -rq "$TMP/codearts/src" "$HERE/vendor/src" 2>/dev/null | wc -l | tr -d ' ')
echo "   与本地 vendor/src 的差异文件数: $DIFF_COUNT"
if [ "$DIFF_COUNT" -gt 0 ]; then
  diff -rq "$TMP/codearts/src" "$HERE/vendor/src" 2>/dev/null | head -20 | sed 's/^/     /'
fi

if [ "$CHECK_ONLY" = "--check" ]; then
  echo
  if [ "$DIFF_COUNT" -eq 0 ]; then
    echo "✅ 已是最新。"
  else
    echo "⬆️  有更新可用。执行  bash scripts/sync-vendor.sh  同步。"
  fi
  exit 0
fi

if [ "$DIFF_COUNT" -eq 0 ]; then
  echo
  echo "✅ 已是最新（$UPSTREAM_HEAD），无需改动。"
  echo "$UPSTREAM_HEAD" > "$STAMP"
  exit 0
fi

echo
echo "③ 备份当前 vendor/src…"
BACKUP="$HERE/vendor/.backup-$(date +%Y%m%d-%H%M%S)"
cp -a "$HERE/vendor/src" "$BACKUP"
echo "   已备份到: ${BACKUP#$HERE/}"

echo "④ 覆盖 vendor/src…"
rsync -a --delete "$TMP/codearts/src/" "$HERE/vendor/src/"
echo "$UPSTREAM_HEAD" > "$STAMP"

# ④b 密钥清洗（安全要求，勿删）：
# 上游的 loomy-product.ts 仍带讯飞 AccessKey 字面量，同步会原样带回来、
# 随下次提交进公开仓库。这里按**字段形态**强制清空这两个字段 ——
# 真值由网关从 <数据目录>/loomy.env 或环境变量注入（src/providers/extended.ts）。
# ⚠️ 本脚本会被提交进仓库，因此**不得**包含真实密钥字面量，只能模式匹配。
LOOMY_PRODUCT="$HERE/vendor/src/loomy-product.ts"
if [ -f "$LOOMY_PRODUCT" ]; then
  sed -i -E "s/(accessKeyId: *')[^']*'/\1'/; s/(accessKeySecret: *')[^']*'/\1'/" "$LOOMY_PRODUCT"
  if grep -qE "accessKey(Id|Secret): *'[^']+'" "$LOOMY_PRODUCT"; then
    echo "   ✗ loomy-product.ts 仍含非空 accessKeyId/accessKeySecret 字面量，" >&2
    echo "     上游格式可能已变化。请手工清空后再提交（防止真实密钥进公开仓库）。" >&2
    exit 1
  fi
  echo "   ✓ loomy-product.ts 密钥字段已确认为空（真值走本地 loomy.env 注入）"
fi

# ④c Google OAuth 凭据清洗（安全要求，勿删）：
# 上游 gemini-oauth.ts 硬编码了 Google OAuth 的 client id/secret（虽然是开源
# CLI 自带的公开值），会被 **GitHub Push Protection 判定为泄露并拒绝整个推送**
# （GH013 / Google OAuth Client ID + Client Secret）。同步会原样带回来，
# 故这里强制清空这两个字面量 —— 真值由环境变量注入
# （`CMDC_PAK_GOOGLE_CLIENT_ID` / `CMDC_PAK_GOOGLE_CLIENT_SECRET`，
#  覆盖逻辑在 resolveClientId / resolveClientSecret，无需改代码）。
# ⚠️ 本脚本会被提交进仓库，因此**不得**包含真实凭据字面量，只能模式匹配。
GEMINI_OAUTH="$HERE/vendor/src/gemini-oauth.ts"
if [ -f "$GEMINI_OAUTH" ]; then
  # 清空单行赋值的字面量；保留类型/结构，注释另行保留。
  sed -i -E "s/(GEMINI_DEFAULT_CLIENT_ID *= *)'[^']*'/\1''/" "$GEMINI_OAUTH"
  sed -i -E "s/(GEMINI_DEFAULT_CLIENT_SECRET *= *)'[^']*'/\1''/" "$GEMINI_OAUTH"
  # 上游也可能把值折到下一行（形如 `= \n  'xxx'`），一并处理。
  sed -i -E "/^export const GEMINI_DEFAULT_CLIENT_(ID|SECRET) =$/{n;s/^  '[^']*'$/  ''/;}" "$GEMINI_OAUTH"
  if grep -qE "GEMINI_DEFAULT_CLIENT_(ID|SECRET) *= *$" "$GEMINI_OAUTH" \
     && grep -qE "GOCSPX-|apps\.googleusercontent\.com" "$GEMINI_OAUTH"; then
    echo "   ✗ gemini-oauth.ts 仍含 Google OAuth 凭据字面量，" >&2
    echo "     上游格式可能已变化。请手工清空后再提交（否则 GitHub 会拒绝推送）。" >&2
    exit 1
  fi
  echo "   ✓ gemini-oauth.ts 的 Google OAuth 凭据已确认为空（真值走环境变量注入）"
fi

# ④c2 第三方开放平台 appid 清洗（安全要求，勿删）：
# 上游 `marvis.ts` 硬编码了 QQ 互联 / 微信开放平台的 appid。它们虽是**公开标识**
# （不是 secret），但 **GitHub Push Protection 仍判定为敏感凭据**，实测在
# 2026-11-15 的同步后收到 "Secrets detected" 告警邮件（commit e843fc2）。
#
# 故与 ④c 同策略：源码里改成从环境变量读取，**不留字面量**。
# 真值用 `MARVIS_QQ_APP_ID` / `MARVIS_WX_APP_ID` 注入；未设置时为空串，
# marvis 登录会明确报「缺少 appid」而不是静默用错值。
#
# ⚠️ 本脚本会被提交进仓库，因此**不得**包含真实 appid 字面量，只能模式匹配。
MARVIS_FILE="$HERE/vendor/src/marvis.ts"
if [ -f "$MARVIS_FILE" ]; then
  # 把 `export const MARVIS_*_APP_ID = '<任意字面量>'` 重写成环境变量读取。
  sed -i -E "s|^export const MARVIS_QQ_APP_ID *= *'[^']*'|export const MARVIS_QQ_APP_ID = (process.env.MARVIS_QQ_APP_ID ?? '').trim()|" "$MARVIS_FILE"
  sed -i -E "s|^export const MARVIS_WX_APP_ID *= *'[^']*'|export const MARVIS_WX_APP_ID = (process.env.MARVIS_WX_APP_ID ?? '').trim()|" "$MARVIS_FILE"
  # 兜底校验：若还有字面量残留（上游格式变了），直接终止，别让告警再次发生。
  if grep -qE "^export const MARVIS_(QQ|WX)_APP_ID *= *'" "$MARVIS_FILE"; then
    echo "   ✗ marvis.ts 仍含 appid 字面量（上游格式可能已变化）。" >&2
    echo "     请手工改成读取环境变量后再提交（否则 GitHub 会发出 secrets 告警）。" >&2
    exit 1
  fi
  echo "   ✓ marvis.ts 的 appid 已改为环境变量读取（无字面量）"
fi

# ④d 本地补丁（功能扩展，勿删）：
# 上游的 Gemini 模型表**硬编码 1 个模型**（用户拍板"不拉远端目录"），
# 而实测账号真正可用 15 个（含 claude-sonnet-4-6 / claude-opus-4-6-thinking）。
# 我们加了两处**增量**改动让它支持动态目录：
#   · gemini-adapter: 新增 `modelsProvider` 选项（缺省仍走静态表，零行为变化）；
#     查表改为「先按完整 id、再回退 canonical」（档位写进模型名的条目需要）
#   · gemini.ts:   `geminiModelSpec` 新增第三参 `allowedModels`
#     （缺省退化为"只允许 gemini-3.8-flash"，与改动前逐字节一致）；
#     支持 `pinnedTier`（固定档位，忽略外部 effort）
#   · gemini-messages: `maxOutputTokens` 必须 > `thinkingBudget`（Claude 系硬要求）
# 补丁以文件形式维护（改一处要动多行，sed 不适用）。
#
# ⚠️ 2026-11-09 新增「档位展开」相关改动（用户要求 12 个独立模型条目）：
#    目录层 `src/core/gemini-catalog.ts::expandTiers` 把
#    `claude-opus-5-5` → `-low`/`-medium`/`-high` 三条；vendor 侧配合三处：
#    ① adapter 查表先按完整 id（否则带后缀的 id 永远查不到）
#    ② `geminiModelSpec` 校验同样先按完整 id（否则判"不在目录中"）
#    ③ `upstream` 在 exact 命中时直接用完整 id（否则拼成 `-high-high`）
#    这三处是本轮实际踩坑后加的，缺任一都会让 12 个条目全部 502。
PATCH_FILE="$HERE/vendor-patches/gemini-dynamic-models.patch"
if [ -f "$PATCH_FILE" ]; then
  if git -C "$HERE" apply --check "$PATCH_FILE" 2>/dev/null; then
    git -C "$HERE" apply "$PATCH_FILE"
    echo "   ✓ 已应用 Gemini 动态模型目录补丁"
  elif git -C "$HERE" apply --check --reverse "$PATCH_FILE" 2>/dev/null; then
    echo "   ✓ Gemini 动态模型目录补丁已在（无需重复应用）"
  else
    echo "   ⚠️ Gemini 补丁无法应用（上游可能已改这些文件）。" >&2
    echo "      请手工核对 vendor/src/gemini{,-adapter}.ts 后更新：" >&2
    echo "      vendor-patches/gemini-dynamic-models.patch" >&2
    echo "      补丁若确实过时，用 git diff 重新生成。" >&2
    exit 1  # ⚠️ 缺失该补丁 ⇒ gemini 只剩 1 个模型且多模型被门控拒绝
  fi
fi

# ④e Qoder 通用签名（`prepareRequest`）—— **2026-10-24 起不再是本地补丁**
#
# 历史上 WASM 有两个签名入口而我们只接了推理那个，故本地打过一个补丁
# （`vendor-patches/qoder-prepare-request.patch`）接上通用的
# `qodercontext_prepareRequest`，供原生搜索（`/api/v1/webSearch/oneSearch`）用。
#
# ⚠️ 上游在 `5fd128e` 已**自带**这个实现（且参数类型更严：`mode: 'auth' | 'sign'`、
#    可选参用 `?` 而非 `| undefined`）。2026-10-24 同步后 `vendor/src/qoder-wasm.ts`
#    与上游逐字节一致 ⇒ **补丁文件已删除**，本步骤一并移除。
#
# 保留这段注释是为了让后人知道「这里曾经有过一个补丁、为什么没了」——
# 否则下一个人看到 `searchViaQoder` 调 `prepareRequest` 会以为漏了什么。

# ④f 腾讯风控指纹 —— **2026-11-06 起不再是本地补丁（上游已全覆盖）**
#
# 历史：2026-10-20 起我们本地维护过 `vendor-patches/tencent-content-fingerprints.patch`，
# 补了 4 条腾讯 400/11128 的触发句（Claude Code 身份句/反馈句、DSH 身份句、
# 以及**我们独有的** x-anthropic-billing-header）。
#
# 现在还需要的理由**已消失**：上游 `a5b3cd1`（2026-11-06）的指纹表有 **7 条**，
# 逐条核过、我们需要的全在里面：
#   1 ZCode gitStatus / 2 Claude 身份句 / 3 Claude 反馈句 / 4 DSH 身份句 /
#   5 DSH Web 运行面 / 6 **Tokens prefixed with @...（DSH 新句）** /
#   7 **x-anthropic-billing-header**（上游终于吸收了）
#
# ⇒ 补丁文件已删除，本步骤一并移除。
#
# ⚠️⚠️ **但「不维护补丁」不等于「不用核对」**：上游的指纹表是它自己实测的，
# 腾讯随时会加新条目。症状固定是「buddy/workbuddy 整轮 400/11128，而其它渠道正常」。
# 排查顺序：
#   1. 抓一份出站 system（或直接拿报障客户端的 system）
#   2. 逐句二分，确认哪一句被拦（**必须逐格实发**，不能凭直觉 ——
#      实测过「整句被拦、前后半句各自放行」这种跨句边界的字面量）
#   3. 若上游还没有该句 ⇒ 重新建补丁；若上游已有 ⇒ 升级 vendor 即可
# 详见 `docs/tencent-fingerprints.md`。

echo "⑤ 类型检查（自有代码）…"
if [ ! -x ./node_modules/.bin/tsc ]; then
  echo "   跳过（未装 typescript）"
else
  if ./node_modules/.bin/tsc --noEmit -p tsconfig.json 2>&1 | head -20; then
    echo "   ✓ 类型检查通过"
  else
    echo "   ⚠️  类型检查有报错（见上）。可回滚："
    echo "        rm -rf vendor/src && mv ${BACKUP#$HERE/} vendor/src"
  fi
fi

echo
echo "⑥ 重启网关让新代码生效"
bash "$HERE/scripts/stop.sh" >/dev/null 2>&1
bash "$HERE/scripts/start.sh" | tail -1

echo
echo "✅ 同步完成（$LOCAL_HEAD → $UPSTREAM_HEAD）"
echo
echo "   ⚠️ vendor 的静态模型表已更新。建议在 Web 控制台点一次"
echo "      「模型管理 → ↻ 重拉」，确认各供应商模型目录正常。"
