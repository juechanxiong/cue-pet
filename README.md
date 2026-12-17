<p align="center">
  <img src="assets/logo.png" width="128" alt="CuePet Logo">
</p>

# CuePet（macOS 多 AI Harness 任务进度通知桌宠）

专为多 AI 编程与桌面助手工作流打造的 **原生 macOS 悬浮任务通知桌宠**：
去掉所有陪玩、摸鱼、随机闲聊与余额记账负担，**只保留最核心的任务进展、任务完成与等待用户输入/授权提醒**，解决 macOS 下 Antigravity (Gemini) / DeepSeek Harness / ZCode (GLM) / GPT (Codex) / Claude 缺少统一弹窗、等待输入提醒与跨窗口多会话直达的痛点。

## 五个形象与自动切换

任一 Harness 产生进度更新、需要你输入/授权或任务完成时，桌宠自动切换为对应角色形象并弹出气泡与提示音；同时将 **展示角色（`harness`）** 与 **真实宿主（`hostHarness`）** 解耦，跨宿主调用模型（如在 Claude Code / DSH 中运行 GLM）也能展示对应形象并精准跳回真实宿主窗口：

| Harness | 默认立绘文件与创作者/上游致谢（详见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)） | 监控信号源 |
|---|---|---|
| **Antigravity / Gemini** | `antigravity.png`（画师：B 站 [`@黑糖小小姐`](https://space.bilibili.com/392781262) · [原视频 `BV1wWkhzjENt`](https://www.bilibili.com/video/BV1wWkhzjENt/)，设定源流 [`@ZipZipPipe`](https://space.bilibili.com/4168597)；非商用 `as-is` 默认演示） | 全局 Hook 插件（`~/.gemini/config/plugins/harness-pet-bridge`）+ `conversation_summaries.db` + 会话 `transcript.jsonl` |
| **DeepSeek** | `dsh.png`（上游：[`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet) `forgiven.webp` · [`PC2005-cloud/dsh-pet`](https://github.com/PC2005-cloud/dsh-pet)，设定原作者 [`@上善无形`](https://space.bilibili.com/4456176) & [`@ZipZipPipe`](https://space.bilibili.com/4168597)；[`CC BY-NC-SA 4.0`](https://creativecommons.org/licenses/by-nc-sa/4.0/)） | `~/.dsh/sessions/**/session.v4.jsonl.zstd`（原生 `libzstd` / 内置 `fzstd` 解码）+ `.dshw-turn.json` |
| **ZCode / GLM** | `glm.png`（上游：[`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet) · [`hunmer/aboutme-pets`](https://github.com/hunmer/aboutme-pets)，设定原作者 [`@ZipZipPipe`](https://space.bilibili.com/4168597)；[`CC BY-NC-SA 4.0`](https://creativecommons.org/licenses/by-nc-sa/4.0/)） | `~/.zcode` 本地日志与 SQLite 数据库 + ZCode / ChatGLM / 智谱清言窗口焦点 + Claude Code / DSH 接入 `glm-*` / `bigmodel.cn` / `z.ai` 自动角色识别 |
| **GPT / Codex** | `gpt.png`（画师：B 站 [`@黑糖小小姐`](https://space.bilibili.com/392781262) · [原视频 `BV1wWkhzjENt`](https://www.bilibili.com/video/BV1wWkhzjENt/)，设定源流 [`@ZipZipPipe`](https://space.bilibili.com/4168597)；非商用 `as-is` 默认演示） | `~/Library/Logs/com.openai.codex/**/codex-desktop-*.log` + `~/.codex/sessions/**/rollout-*.jsonl` + `codex.db` / `state_5.sqlite` / `logs_2.sqlite` |
| **Claude** | `claude.png`（画师：B 站 [`@黑糖小小姐`](https://space.bilibili.com/392781262) · [原视频 `BV1wWkhzjENt`](https://www.bilibili.com/video/BV1wWkhzjENt/)，设定源流 [`@ZipZipPipe`](https://space.bilibili.com/4168597)；非商用 `as-is` 默认演示） | `~/Library/Application Support/Claude` OPFS 实时流 + `{claude-code-sessions,local-agent-mode-sessions}` + `~/.claude/projects/**/*.jsonl` + 可选 Claude Code Hook |

> **代码与素材许可说明**：本仓库原创代码、脚本、原创淡彩二次元看板娘应用图标（`assets/logo.png`、`assets/AppIcon.icns`）与 `assets/sounds/` 下的 4 段原创纯数学合成默认提示音均采用 **[MIT License](LICENSE)** 开源；`assets/sprites/` 下的角色立绘素材**不在 MIT 覆盖范围内，严禁用于任何商业用途**（支持在 `~/.harness-pet/` 零编译热替换）。完整创作者致谢、素材溯源与权利人即时下架承诺见下文 **[特别致谢与开源/素材声明](#特别致谢与开源素材声明credits--provenance)** 及 **[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)**。

## 安装与分发说明（为什么推荐源码一行构建）

### 系统与环境要求

- **操作系统**：`macOS 13.0`（Ventura）及以上（原生支持 Apple Silicon 与 Intel）
- **编译工具链**：Xcode Command Line Tools（提供 `swiftc` 与系统原生框架）。若尚未安装，先在终端执行：
  ```bash
  xcode-select --install
  ```

### 一行克隆、编译、持久化签名并启动

```bash
git clone https://github.com/juechanxiong/cue-pet.git && cd cue-pet && ./build.sh
```

> **CI / 无头构建选项**：如果只需编译、签名并安装到 `/Applications/HarnessPet.app` 而不自动拉起桌面进程，可附加 `--no-launch` 参数：
> ```bash
> ./build.sh --no-launch
> ```

### 为什么强烈推荐源码一行构建（而非下载预编译 `.dmg` / `.zip`）

1. **免除 Apple Developer ID 付费公证门槛，零 Gatekeeper 隔离阻断**：
   未经付费 Apple Developer ID 公证（Notarization）的预编译 macOS `.app` 从浏览器下载后会被自动打上 `com.apple.quarantine` 隔离标记，触发 macOS Gatekeeper「无法打开 / 已损坏」拦截。本仓库为纯原生 Swift 单目标工程（零第三方二进制包依赖），本机 `swiftc -O` 数秒内即可完成 Release 编译，产物天然受当前 macOS 系统信任，无需关闭或绕过任何系统安全策略。
2. **自动生成 `"HarnessPet Local Signer"` 本地持久化证书，升级永不掉辅助功能（TCC）权限**：
   若使用传统的 `codesign --sign -`（Ad-hoc 临时签名），每次 `git pull` 重新编译都会改变二进制哈希，导致 macOS TCC 静默废除辅助功能授权（系统设置里开关看似仍亮着，但 `AXIsProcessTrusted()` 已返回 `false`）。`build.sh` 会在本机专用钥匙串 `~/.harness-pet/signing.keychain-db` 自动创建并复用长期自签名代码签名证书 **`"HarnessPet Local Signer"`**（按精确证书 SHA-1 指纹签名），保持稳定的证书根（Designated Requirement），后续任意 `git pull && ./build.sh` 升级均 **永久保留辅助功能授权**（极端环境下若钥匙串不可用，也会自动回退至 `--sign -`，绝不阻塞构建）。

### 首次一次性辅助功能（Accessibility）权限设置

1. 首次启动后，右键桌宠（或点击顶部状态栏图标）→ 点击 **「授予辅助功能权限（用于精准跳回会话）…」**。
2. 系统会自动跳转到 **`系统设置 → 隐私与安全性 → 辅助功能`**，在列表中找到并开启 **HarnessPet**（`/Applications/HarnessPet.app`，显示名 `AI 任务桌宠`）。
   - *提示*：如果此前安装过旧签名版本，建议先选中旧条目点 `-` 移除，再重新开启一次。
3. 开启后可通过以下命令确认最新启动记录显示 `axTrusted=true`：
   ```bash
   tail -n 5 ~/.harness-pet/navigator.log
   ```

### 一行卸载命令

```bash
pkill -x HarnessPet; rm -rf /Applications/HarnessPet.app ~/.gemini/config/plugins/harness-pet-bridge ~/.harness-pet
```

> 如需保留你在 `~/.harness-pet/sprites/` 和 `~/.harness-pet/sounds/` 中配置好的自定义皮肤与音效，把命令末尾的 `~/.harness-pet` 去掉即可。

## 已验证宿主版本与能力矩阵（Tested Host Matrix）

以下宿主版本均已在 macOS 实机（验证环境：`macOS 26.7.3 arm64` / `Apple Swift 6.3.3`，应用最低支持 `macOS 13.0+`）完成端到端状态监控与多会话精准直达测试：

| 宿主 (Harness) | macOS 实测已验证版本 | 状态监控信号源 | 会话精准直达机制 | 会话跳转依赖 `AX` | 上游宿主升级 / 未授权 `AX` 时的优雅降级行为 |
|---|---|---|---|---|---|
| **Antigravity / Gemini** | `Antigravity.app 2.41.1` (`com.google.antigravity`) | 全局生命周期 Hook（`~/.gemini/config/plugins/harness-pet-bridge`）+ 只读 SQLite WAL（`conversation_summaries.db`）+ 会话 `transcript.jsonl` | `AXUIElement` 定位侧栏 `/c/<conversationId>` 链接（侧栏折叠时单次自动展开；跨项目过滤视图下先调用 `antigravity://open?project=<projectId>` 切项目后再定位） | **需要（Yes）** | 未授权 `AX` 或侧栏 UI 变更时，自动退化为激活 `Antigravity.app` 主窗口（若有 `projectId` 仍通过原生 `antigravity://` 深链唤起对应项目窗口）；监控提醒不受影响 |
| **DeepSeek Harness (DSH)** | `DeepSeek Harness.app 0.2.2-rc.5` (`com.deepseek.dsh`) | `~/.dsh/sessions/**/session.v4.jsonl.zstd`（原生 `libzstd` / 内置 `fzstd` 流式解压）+ `~/.dsh/.dshw-turn.json` | `AXUIElement` 扫描左侧会话列表（`AXRow` / `AXOutlineRow` / `AXLink` / `AXCell` / `AXButton`）匹配会话标题并触发跳转 | **需要（Yes）** | 未授权 `AX` 或侧栏节点结构变化时，安全退化为激活并置顶 `DeepSeek Harness.app` 主窗口；ZSTD 流式任务监控不受影响 |
| **ZCode / GLM** | `ZCode.app 4.2.1` (`dev.zcode.app`, build `4.2.1.11467`) | `~/.zcode/v2/logs/*.log` + `~/.zcode/cli/log/zcode-*.jsonl` + 只读 SQLite（`db.sqlite`、`tasks-index.sqlite`）；跨宿主调用 `glm-*` 自动解耦识别 | 原生 ZCode 通过左侧栏专用 `AXList → AXGroup` 任务行直接触发 `AXPress`（避开安全弹窗与子按钮）；跨宿主 GLM 自动路由回真实宿主（Claude / DSH） | **原生 ZCode 需要（Yes）**（Claude 宿主免 `AX`） | 未授权 `AX` 或未匹配到任务行时，直接激活 `ZCode.app` 主窗口且绝不误触置顶/归档/删除子按钮 |
| **GPT / Codex** | `ChatGPT.app 26.1212.41730` (`com.openai.codex`, build `42668`；内置 `codex-cli 0.178.0-alpha.5`) | `~/Library/Logs/com.openai.codex/**/codex-desktop-*.log` + 只读 SQLite（`codex.db`、`state_5.sqlite`、`logs_2.sqlite`）+ `~/.codex/sessions/**/rollout-*.jsonl` | 本地 Codex 线程（`01...`）走官方深链 `codex://threads/<threadId>`；ChatGPT / Work 会话通过 `ChatGPT.app` Electron `second-instance` 参数应用内直达（不弹浏览器），带 `AX` 侧栏回退 | **不需要（No，主路径免 `AX`）** | 主路径完全免 `AX`；若未来上游深链路由调整，自动尝试 `AX` 侧栏标题匹配回退，最终保底唤起 `ChatGPT.app` 主窗口 |
| **Claude** | `Claude.app 19.28495.1` (`com.anthropic.claudefordesktop`) + Claude Code CLI（JSONL / Hook） | Desktop 聊天 OPFS 实时流（`File System/**/t/**` + IndexedDB/LocalStorage）+ `{claude-code-sessions,local-agent-mode-sessions}` + `~/.claude/projects/**/*.jsonl` + 可选 Hook | 桌面任务走 `claude://code/needs-input?session=local_...` 或 `claude://code/continue?session=local_...`；CLI 会话走 `claude://resume?session=<uuid>`；网页聊天走 `claude://claude.ai/chat/<uuid>`，带 `AX` 回退 | **不需要（No，主路径免 `AX`）** | 主路径完全免 `AX`；若无有效会话 ID 或深链变更，自动回退至 `AX` 侧栏匹配并保底激活 `Claude.app` 或终端窗口 |

## 角色自动切换优先级

1. **等待你输入 / 等待你授权**（最高优先级）：立即切到对应角色，弹持久化气泡与提示音，不会被点击其他窗口顶掉。
2. **任务完成 / 出错提醒**：切到刚完成或出错的对应角色并弹窗（点击或超时自动收起）。
3. **新启动的运行任务**：其他 Harness 新开始执行任务（`idle → working`）时高优切过去展示进度；对于早已在后台长驻运行的会话，不会在你点击其他 App 后每两秒抢回形象（右键也可勾选「长驻后台运行中强行接管角色」开启严格锁定）。
4. **鼠标点击 / 窗口切换**：点击 Antigravity / DeepSeek Harness / ZCode (ChatGLM) / ChatGPT (Codex) / Claude 任意主窗口，或通过 Cmd-Tab / AltTab / Dock 切过去，桌宠立即切换为该 App 对应形象（自动过滤 Electron `.helper` 子进程）；右键桌宠手动切角不会误回弹。

## 核心交互与原生深链 + AX 多会话直达

- **最高优先级提醒（等待输入 / 等待授权）**：橙色/红色呼吸光环 + 持久化漫画气泡（不自动消失，直到回复或点击 `×`）+ 提示音，跨所有 macOS 桌面空间和全屏窗口可见，且 **不抢占键盘焦点**。
- **点击桌宠气泡或 macOS 系统通知横幅，精准直达对应 Session**（不只是切回 App）：
  - **Antigravity / Gemini**：通过辅助功能（AX）定位侧栏精确 `/c/<conversationId>` 链接直达会话（侧栏收起时单次自动展开；若窗口处于其他项目过滤视图，自动触发 `antigravity://open?project=<projectId>` 切换项目后再精准定位）。
  - **DeepSeek Harness (DSH)**：通过 AX 定位左侧「会话」列表匹配标题的条目并直接切换至该会话。
  - **ZCode / GLM**：原生 ZCode 会话通过专用 `AXList → AXGroup` 侧栏任务行一键直达（不触发弹窗阻断）；在 Claude Code 或 DSH 内运行 GLM 模型时自动按 `hostHarness` 路由回 Claude 或 DSH 的精确会话。
  - **GPT / Codex**：本地 Codex 线程通过官方深链 `codex://threads/<threadId>` 免 AX 直达；ChatGPT 桌面会话通过 `ChatGPT.app` 原生 `second-instance` 参数在应用内免 AX 直达（绝不弹外部浏览器），并支持 AX 侧栏回退。
  - **Claude**：Claude Desktop 本地任务通过 `claude://code/needs-input?session=local_...` / `claude://code/continue?session=local_...` 免 AX 直达；Claude Code CLI 会话通过 `claude://resume?session=<uuid>` 免 AX 直达；普通聊天会话（`chat:<uuid>`）通过官方深链 `claude://claude.ai/chat/<uuid>` 免 AX 秒级直达。
  - **macOS 系统通知横幅联动**：开启「同时发 macOS 系统通知横幅」后，点击右上角系统横幅同样会自动消警并直达上述精确会话（`UNUserNotificationCenterDelegate`）。
- **同 App 多会话独立追踪**：同一 App 内多个会话并发运行时互不覆盖，后台其他会话的步骤更新不会冲掉已完成/待输入会话的提醒；气泡支持 `1/N ▸` 轮询切换多条待处理会话，右键菜单提供跨五大宿主的「直达运行中/最近会话」子菜单。
- **像素级镂空穿透 & 靠左翻转**：透明像素 100% 鼠标穿透、窗外移动零布局开销；支持自由拖拽与边缘吸附，贴左侧边缘时自动水平镜像翻转。
- **右键 / 顶部状态栏菜单**：实时查看 **五个 Harness** 状态（含 `🟠` 待输入、`🔵` 进行中、`🟢` 已完成、`🔴` 出错告警）、一键测试五角色通知与音效、**自定义角色皮肤**（内置 Apple Vision 智能主体抠图与绿幕精抠，一键选图零命令行换肤与恢复默认）、**自定义上传提示音**（支持按状态/按角色一键导入多格式音频、即时试听、音量调节与恢复默认）、调节桌宠大小（76 / 92 / 112 / 136px）、开关提示音/紧凑进度条/系统通知横幅/子代理静音/Codex 定时心跳静音、以及基于 `ServiceManagement.SMAppService` 的开机自动启动。

## 自定义角色皮肤（菜单一键 AI 抠图上传 & 单立绘热替换）

支持 **`PNG` / `JPG` / `WebP` / `HEIC` / `GIF` / `TIFF` / `BMP`** 全系列常见图片，**无需手动改名、无需敲命令行、零重启 0 秒即时生效**：

1. **菜单一键上传（推荐）**：右键桌宠（或点击顶部状态栏图标）→ **自定义角色皮肤…** → 选择要替换的角色：
   - **上传图片（智能抠图 · 推荐）…**：自动识别已透明 PNG/WebP、白底/彩底角色插画（调用 macOS 原生 `Vision` 神经网络提取主体并去除边缘白边/背景光晕）或 `#00FF00` 绿幕图，导入后立即切换至该角色预览并在菜单持久显示原文件名。
   - **更多精细模式 & 一键还原**：同时提供 **「上传图片（强制 AI 主体抠图）…」**（适合带圆角阴影的窗口截图）、**「上传绿幕图（#00FF00 去溢色精抠）…」**、**「原样导入（不抠图）…」**、**「立即预览该角色」**、单角色 **「恢复默认立绘」** 以及 **「全部恢复默认皮肤」**。
2. **手动拖入文件（`~/.harness-pet/sprites/`）**：也可右键 → **自定义角色皮肤… → 打开自定义皮肤目录…**，将透明背景 PNG 按以下文件名放入（10 秒内自动检测变更、紧致裁剪并重算鼠标穿透区域）：
   - `antigravity.png`（Antigravity / Gemini）
   - `dsh.png`（DeepSeek）
   - `glm.png`（ZCode / GLM）
   - `gpt.png`（GPT / Codex）
   - `claude.png`（Claude）

仓库亦保留独立命令行批量抠图脚本供终端自动化调用：

```bash
# 白底角色插画一键神经网络 + 边缘去白边抠图：
swift tools/vision_cutout.swift /path/to/character.png ~/.harness-pet/sprites/antigravity.png

# 纯绿幕（#00FF00）角色图去溢色精抠：
swift tools/chroma_cutout.swift /path/to/greenscreen.png ~/.harness-pet/sprites/claude.png
```

## 自定义提示音（菜单一键上传 & 多格式热替换）

支持 **`wav` / `mp3` / `m4a` / `aac` / `caf` / `aiff` / `aif` / `flac`** 全系列 macOS 原生音频格式，零重启即时生效：

1. **菜单一键上传（推荐）**：右键桌宠（或点击顶部状态栏图标）→ **自定义提示音…**：
   - **按状态单独上传 / 试听 / 恢复默认**：支持 `任务完成`、`等待输入`、`等待授权`、`任务出错` 4 种提醒状态独立配置，并在菜单内持久显示上传时的原始文件名（上传成功后自动开启提示音并即时试听）。
   - **一键上传通用提示音（应用到全部状态）…**：选择一个音频文件即可同时覆盖全部 4 种状态。
   - **按角色单独设置提示音**：可为 Antigravity、DeepSeek、ZCode / GLM、GPT / Codex、Claude 分别上传角色通用音效或「角色 + 状态」专属音效。
   - **提示音音量 & 目录管理**：内置 `30%` / `60%` / `80%` / `100%` 音量切换与试听、一键打开 `~/.harness-pet/sounds/`（自动生成 `使用说明.txt`）及「全部恢复默认提示音」。
2. **手动拖入文件（`~/.harness-pet/sounds/`）**：也可直接按命名放入音频文件，按以下优先级（由高到低）自动解析：
   - **角色 + 状态专属**：`<harness>_<cue>.<ext>`（例如 `dsh_task_done.mp3`、`claude_approve_wait.m4a`）
   - **角色通用**：`<harness>.<ext>`（`antigravity` / `dsh` / `glm` / `gpt` / `claude`，例如 `dsh.mp3`）
   - **全局状态**：`task_done.<ext>`、`ask_input.<ext>`、`approve_wait.<ext>`、`error_alert.<ext>`
   - **内置默认音效（100% 原创 MIT 萌系合成音效）**：`HarnessPet.app` 捆绑 4 段契合淡彩 Q 版画风的原创纯数学合成 `.wav`（`task_done.wav` 星光八音盒完成音 / `ask_input.wav` Q 弹气泡提问音 / `approve_wait.wav` 小铃铛轻摇提醒音 / `error_alert.wav` 软萌小泄气音）及系统回退音效

## 可选：为 Claude Code CLI 接入即时 Hook

如果你使用终端版 Claude Code，可在 `~/.claude/settings.json` 的 `hooks` 中把 `Stop`、`Notification`、`PermissionRequest`、`PreToolUse`、`PostToolUse`、`UserPromptSubmit` 指向：

```bash
/usr/bin/python3 /path/to/cue-pet/hooks/claude-hook/claude_notify_pet.py
```

也可以通过向 `~/.harness-pet/events.jsonl` 追加一行 JSON 手动推送任意提醒（支持可选 `hostHarness` 与 `projectId`）：

```json
{"harness":"antigravity","hostHarness":"antigravity","phase":"needs_input","title":"任务确认","detail":"请选择下一步方案"}
```

## 特别致谢与开源/素材声明（Credits & Provenance）

CuePet 的诞生离不开 B 站 AI 拟人创作者社区与开源桌宠生态的珠玉在前。谨向以下所有画师、角色设定原作者与开源项目维护者致以最诚挚的谢意（完整逐文件溯源见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)）：

### 1. B 站画师与角色设定创作者致谢

- **`@黑糖小小姐`**（[B 站主页](https://space.bilibili.com/392781262) · [形象创作动态](https://www.bilibili.com/opus/1277816722664980481) · [原视频 `BV1wWkhzjENt`](https://www.bilibili.com/video/BV1wWkhzjENt/)）：`antigravity.png`、`gpt.png`、`claude.png` 淡彩 Q 版形象出处；
- **`@ZipZipPipe`**（[B 站主页](https://space.bilibili.com/4168597) · [AI 娘化设定原帖](https://www.bilibili.com/opus/1233069202138464289)）：AI 娘化社区经典角色服饰与设定原作者；
- **`@上善无形`**（[B 站主页](https://space.bilibili.com/4456176) · [原型与非商用声明](https://www.bilibili.com/opus/1247156596114456581)）：DeepSeek 角色原型设定原作者；
- **`@丩卩夂忄`**（[B 站主页](https://space.bilibili.com/4494421) · [AI 娘化设定整理帖](https://www.bilibili.com/opus/1273519324419588136)）：社区 AI 娘化设定规范整理与 Q 版比例参考。

### 2. 开源社区项目与灵感致谢

- **[`lokicorvus/crosspet`](https://github.com/lokicorvus/crosspet)**：`dsh.png`（基于 `forgiven.webp` 细化调色）与 `glm.png` 的上游 `CC BY-NC-SA 4.0` Q 版立绘基础与跨平台 AI 桌宠先行探索；
- **[`hunmer/aboutme-pets`](https://github.com/hunmer/aboutme-pets)**：`glm.png` Q 版素材整理与多角色桌宠参考；
- **[`PC2005-cloud/dsh-pet`](https://github.com/PC2005-cloud/dsh-pet)**：DeepSeek 任务状态通知桌宠设计灵感与生态参考；
- **[`MeteorNOX/DeepSeek-Balance-Whale-Widget` (`dsh-whale-widget`)](https://github.com/MeteorNOX/DeepSeek-Balance-Whale-Widget)**：悬浮小挂件设计思路参考与开源素材溯源规范借鉴；
- **[`101arrowz/fzstd`](https://github.com/101arrowz/fzstd)**（Arjun Barrett）：MIT 协议高性能纯 JS Zstandard 解压库。

### 3. 许可范围、非商用与权利人优先（Takedown）声明

- **代码、原创图标与合成音效许可（MIT）**：本仓库全部原创源代码、构建脚本、Hook、文档、原创淡彩二次元看板娘应用图标（`assets/logo.png`、`assets/AppIcon.icns`），以及 `assets/sounds/` 下由纯数学波形合成的 4 段原创默认提示音（`task_done.wav`、`ask_input.wav`、`approve_wait.wav`、`error_alert.wav`）均采用 **[MIT License](LICENSE)** 开源；
- **角色立绘边界（严禁商用）**：`assets/sprites/` 下的 5 张角色立绘素材**不在 MIT 许可覆盖范围内，严禁用于任何商业用途**。其中 `dsh.png` 与 `glm.png` 及其衍生修改遵循 **[`CC BY-NC-SA 4.0`](https://creativecommons.org/licenses/by-nc-sa/4.0/)**（署名-非商业性使用-相同方式共享）；[`@黑糖小小姐`](https://space.bilibili.com/392781262) 的 3 张 Q 版形象（`antigravity.png`、`gpt.png`、`claude.png`）仅作为非官方个人开源效率工具的本地默认演示按 `as-is` 原样随附（著作权归各自原作者所有，不授予任何商业许可或再许可），用户可随时通过 `~/.harness-pet/sprites/` 与 `~/.harness-pet/sounds/` 零编译热替换；
- **商标与非官方声明**：`Antigravity`、`Gemini`、`DeepSeek`、`ZCode`、`GLM`、`ChatGPT`、`Codex`、`Claude` 等名称均为各自所属公司的商标，本项目为个人非官方开源工具，与上述公司无关；
- **权利人联系与即时下架承诺（Takedown）**：衷心感谢上述所有创作者为社区带来的优秀作品！若任何原作者对署名方式或素材随附有任何异议，请随时在 GitHub 提交 Issue，我们将在核实后**无条件第一时间更新署名、替换或移除对应素材**。
