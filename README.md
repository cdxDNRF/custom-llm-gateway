# dsh-llm-gateway

将多家平台及官方模型渠道统一包装为**本地 OpenAI / Anthropic 双协议兼容网关**，内置独立 Web 控制台、多账号池、用量统计与 Windows / WSL 双端运行脚本。

> **上游参考说明**：本项目的认证逻辑、多账号池与多数渠道协议适配层**参考并复用**了开源项目 [deepseek-harness-codearts（dsh-codearts-auth）](https://gitee.com/iJetLi/deepseek-harness-codearts)（MIT 协议，源码位于 `vendor/`，详见 `vendor/SOURCE.md`）；Gemini Web 渠道参考并集成了 [magpie-gemini-web](https://github.com/BUKOWSKIREAL/magpie-gemini-web)（MIT 协议）与 [gemini-web2api-go](https://github.com/zexadev/gemini-web2api-go) 后端；在其基础上独立构建了本地 HTTP 网关、OpenAI ⇄ Anthropic 协议转换、Vertex AI / Gemini Web 支持、原生搜索接管、可视化用量面板与本地客户端兼容修复。

> ⚠️ **合规与风险提示**：部分渠道通过模拟官方客户端身份头调用未公开接口来复用个人订阅额度，**可能违反相应平台的用户协议并导致限流或封禁**。本项目仅限个人学习与测试，**请勿使用主力账号**，所有风险自负。

---

## 快速开始

```bash
git clone git@github.com:cdxDNRF/custom-llm-gateway.git dsh-llm-gateway
cd dsh-llm-gateway
pnpm install                 # 或 npm install
bash scripts/start.sh        # 启动网关与守护进程（幂等）
```

启动后访问 **http://127.0.0.1:8790/** 打开 Web 控制台，在「供应商」页开启需要的渠道并登录/配置凭据即可。

```bash
bash scripts/status.sh       # 查看运行状态
bash scripts/stop.sh         # 停止服务
```

### Windows 运行方式

提供两套入口脚本（均支持后台常驻与崩溃自动重启，详情见 [docs/how-to-run.md](docs/how-to-run.md)）：

- **直接运行在 Windows（推荐，省内存）**：使用 `scripts/windows-win/` 下的 `Start-Gateway-Win-Silent.bat`（无窗口启动 + 系统托盘图标）、`Gateway-Tray-Win.bat`（单独拉起托盘：右键可重启/启停/关闭/看日志）、`Start-Gateway-Win-Hidden.bat`（后台 cmd）、`Start-Gateway-Win.bat`（前台日志窗口）、`Status-Gateway-Win.bat`、`Stop-Gateway-Win.bat`，首次运行会自动依赖安装，说明见 `scripts/windows-win/README.md`。
- **运行在 WSL 中**：使用 `scripts/windows/` 下的 `Start-Gateway.bat`、`Status-Gateway.bat`、`Stop-Gateway.bat`、`Autostart-Gateway.bat`。

> 两套方案共用同一组端口（`8790` 与 `3901–3920`），**同一时间只可运行其中一套**；两端的数据目录相互独立。

---

## 接入方式

网关同时暴露 **OpenAI Chat Completions**（`/v1/chat/completions`）与 **Anthropic Messages**（`/v1/messages`）两套兼容入口，可二选一：

| 接入模式 | Base URL | 模型 ID 写法 | 适用场景 |
|---|---|---|---|
| **聚合端点** | `http://127.0.0.1:8790/v1`（OpenAI）<br>`http://127.0.0.1:8790`（Anthropic Base） | `供应商/模型`<br>如 `buddy/glm-5.3`、`vertex/gemini-3.8-flash` | 一个配置接入全部已启用渠道 |
| **独立端口** | `http://127.0.0.1:<端口>/v1` | 裸模型名<br>如 `glm-5.3` | 仅需单个渠道、需要端口隔离 |

Web 控制台（`http://127.0.0.1:8790/`）提供：

- **供应商开关 & 账号池**：热启停渠道、多账号优先级排序、停用/删除、限流自动换号、限流状态重置与真请求重测
- **签到与配额**：一键签到、余额 / 配额窗口查询（Google `VALIDATION_REQUIRED` 验证时直接展示跳转验证与复制链接按钮）
- **模型管理**：按模型启停、搜索过滤、上游倍率/思考档位（`reasoning_effort`）标识、重拉上游目录
- **网关与数据页**：本机与局域网实时接入地址、渠道原生搜索开关、近 300 条日志、调用热力图与每日耗时/Token 统计

---

## 已支持渠道（23 家）

默认仅开启少数通用渠道，其余均可在控制台右上角「供应商开关」中按需开启：

| id | 展示名 | 端口 | 默认 | 登录 | 签到 | 余额/配额 | 协议说明 |
|---|---|---|---|---|---|---|---|
| `buddy` | CodeBuddy (腾讯) | 3901 | ✅ 开 | ✅ | ✅ | ✅ | OpenAI 兼容（含永久积分锁） |
| `workbuddy` | WorkBuddy (国际版) | 3902 | ✅ 开 | ✅ | — | ✅ | OpenAI 兼容 |
| `trae` | TRAE (字节) | 3903 | ✅ 开 | ✅ | ✅ | ✅ | SOLO 自定义 SSE |
| `qoder` | Qoder | 3904 | ✅ 开 | ✅ | ✅ | ✅ | 加密信封 |
| `qodercn` | Qoder (中国版) | 3905 | 关 | ✅ | ✅ | ✅ | 加密信封 |
| `codearts` | CodeArts (华为云) | 3906 | 关 | ✅ | ✅ | ✅ | OpenAI 兼容 |
| `lobsterai` | LobsterAI (有道) | 3907 | 关 | ✅ | ✅ | ✅ | OpenAI 兼容 |
| `cline` | Cline | 3908 | 关 | ✅ | — | — | OpenAI 兼容 |
| `loomy` | Loomy (讯飞) | 3909 | 关 | ✅ | — | ✅ | OpenAI 兼容 |
| `raccoon` | Raccoon (商汤) | 3910 | 关 | ✅ | — | ✅ | OpenAI 兼容 |
| `minimax` | MiniMax Code | 3911 | 关 | ✅ | — | ✅ | OpenAI 兼容 |
| `zcode` | ZCode (智谱) | 3912 | 关 | ✅ | — | ✅ | OpenAI 兼容（含 Captcha 自动生成） |
| `gemini` | Gemini Code Assist | 3913 | 关 | ✅ | — | ✅ | Google Cloud Code Assist |
| `opencode` | OpenCode (Zen) | 3914 | ✅ 开 | ✅ | — | — | OpenAI 兼容（支持匿名免费模型） |
| `accio` | Accio (阿里) | 3915 | 关 | ✅ | — | ✅ | OpenAI 兼容 |
| `officeace` | OfficeAce (果办) | 3916 | 关 | ✅ | — | — | OpenAI 兼容 |
| `build` | AI Studio Build | 3917 | 关 | ✅ | — | — | WebSocket 中继（上游已停用，界面隐藏） |
| `aistudio` | AI Studio (API Key) | 3918 | 关 | ✅ | — | — | Gemini REST（亦提供 `/v1/decisions`） |
| `vertex` | Vertex AI (GCP) | 3919 | 关 | ✅ | — | — | Service Account OAuth + `/endpoints/openapi` |
| `geminiweb` | Gemini Web | 3920 | 关 | ✅ | — | — | 网页端 Cookie + 托管本地 `gemini-web2api-go` 后端 |
| `doubao` | 豆包 (Doubao) | 3921 | 关 | ✅ | ✅ | ✅ | 网页端 Cookie（`sessionid`）+ 会话复用 + 沙箱签到 |
| `today` | Today (国内版) | 3922 | 关 | ✅ | — | ✅ | `todayai.cn` Cookie 换 JWT + 轮询对话 |
| `todayintl` | Today (国际版) | 3923 | 关 | ✅ | — | ✅ | `today.ai` Cookie 换 JWT + 轮询对话 |

### 特殊渠道配置

- **Google 系列（`gemini` / `aistudio` / `vertex` / `geminiweb`）代理与 OAuth**：
  在数据目录放置 `gemini.env`（或设置环境变量 `GATEWAY_GEMINI_PROXY`）：
  ```ini
  PROXY=http://127.0.0.1:7897
  # 仅 gemini 渠道 OAuth 登录需要：
  CMDC_PAK_GOOGLE_CLIENT_ID=你的ClientID
  CMDC_PAK_GOOGLE_CLIENT_SECRET=你的ClientSecret
  ```
- **Gemini Web（`geminiweb`）**：参考集成自 [magpie-gemini-web](https://github.com/BUKOWSKIREAL/magpie-gemini-web)，通过无痕窗口复制 `gemini.google.com` 的完整 `cookie` 请求头（需含 `OSID`）登录；Go 后端二进制（`4.33.0-magpie.1`）与账号库存放于 `data/gemini-web/`（已在 `.gitignore` 忽略），后续更新版本/哈希见 `src/providers/geminiweb-backend.ts`。
- **Loomy（`loomy`）**：在数据目录放置 `loomy.env`，配置 `LOOMY_ACCESS_KEY_ID` 与 `LOOMY_ACCESS_KEY_SECRET`。

---

## 配置与数据目录

- **默认数据目录**：Linux/WSL 为 `~/.dsh-llm-gateway`；Windows 原生为 `%USERPROFILE%\.dsh-llm-gateway-win`（可通过环境变量 `GATEWAY_HOME` 覆盖）。
- **主要环境变量**：`GATEWAY_HOME`（数据目录）、`GATEWAY_PORT`（控制台与聚合端口，默认 `8790`）、`GATEWAY_GEMINI_PROXY`（Google 域名分流代理）、`ZCODE_CHROME_PATH`（ZCode Captcha 浏览器路径）。
- **安全说明**：默认只监听 `127.0.0.1`；如需局域网访问或加鉴权，可在 `config.json` 中设置 `"host": "0.0.0.0"` 与 `"accessToken"`，凭据均只存在本地数据目录（已纳入 `.gitignore`），**切勿提交到仓库**。

---

## 校验与开发文档

```bash
bash scripts/typecheck.sh     # TypeScript 类型检查（排除上游旧版类型漂移）
bash scripts/selfcheck.sh     # 项目结构、补丁、风控与渠道回归自检
bash scripts/sync-vendor.sh   # 同步 vendor 上游更新（支持 --check）
```

| 路径 | 说明 |
|---|---|
| `src/` | 网关自有代码（`core/` 协议与 HTTP 服务、`providers/` 渠道接线、`main.ts`） |
| `vendor/src/` | 参考/复用的 [dsh-codearts-auth](https://gitee.com/iJetLi/deepseek-harness-codearts) 源码（详见 `vendor/SOURCE.md`） |
| `web/` | 控制台前端（原生 HTML/CSS/JS，零构建依赖） |
| `docs/architecture.md` | 整体架构、Cordis 上下文适配与协议映射 |
| `docs/how-to-run.md` | 运行方式、守护进程与常见问题 |
| `docs/model-updates.md` | 模型目录更新与 `sync-vendor.sh` 机制 |
| `docs/stream-timeouts.md` | 长上下文流式超时与重试策略 |
| `docs/tencent-fingerprints.md` | 腾讯系渠道风控指纹改写说明 |
| `docs/gemini-decisions.md` | AI Studio `/v1/decisions` 决策打分接口说明 |
| `docs/build-channel.md` | Build 渠道机制说明（上游已停用） |
| `docs/lan-access.md` | 局域网 / 移动端远程访问配置 |

---

## 许可与致谢

- 网关自有代码采用 **MIT** 协议（见 `LICENSE`）。
- 认证与部分渠道底层适配**参考并复用**自 [deepseek-harness-codearts](https://gitee.com/iJetLi/deepseek-harness-codearts)（MIT 协议，详见 `vendor/LICENSE` 与 `vendor/SOURCE.md`）。
- Gemini Web 渠道的后端封装、Cookie 校验、流式引用剥离与思考档位映射**参考并借鉴**自 [magpie-gemini-web](https://github.com/BUKOWSKIREAL/magpie-gemini-web)（MIT 协议）及其封装的 [gemini-web2api-go](https://github.com/zexadev/gemini-web2api-go)（便于后续跟随上游发布新模型与后端补丁）。
