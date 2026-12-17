---
name: Bug 反馈 / 宿主适配问题 (Bug Report)
about: 反馈状态监控漏报/误报、点击气泡跳转会话失败或宿主版本升级后的兼容问题
title: "[Bug] <宿主名称>: <一句话简述问题>"
labels: ["bug"]
---

## 1. 问题描述（Bug Description）

<!-- 请简述发生了什么问题，例如：任务完成后未弹窗、等待授权未响铃、或点击气泡只激活了窗口但没有跳到对应会话。 -->

## 2. 复现步骤（Steps to Reproduce）

1. 打开宿主应用 `...` 并启动会话
2. 执行操作 `...`
3. 观察到桌宠表现为 `...`，预期表现为 `...`

## 3. 环境与宿主版本信息（Environment & Host Version）

- **macOS 版本与芯片架构**（终端运行 `sw_vers && uname -m`）：
  - 示例：`macOS 15.x / 26.x (arm64)`
- **CuePet 版本 / Commit**（终端运行 `git rev-parse --short HEAD`）：
  - Commit：
- **目标 Harness 宿主名称与精确版本号**：
  <!-- 可在终端运行以下命令读取精确版本号：
       defaults read "/Applications/Antigravity.app/Contents/Info" CFBundleShortVersionString
       defaults read "/Applications/DeepSeek Harness.app/Contents/Info" CFBundleShortVersionString
       defaults read "/Applications/ZCode.app/Contents/Info" CFBundleShortVersionString
       defaults read "/Applications/ChatGPT.app/Contents/Info" CFBundleShortVersionString
       defaults read "/Applications/Claude.app/Contents/Info" CFBundleShortVersionString
  -->
  - 宿主名称（Antigravity / DeepSeek Harness / ZCode / ChatGPT·Codex / Claude / Claude Code CLI）：
  - 宿主版本号（`CFBundleShortVersionString` / `--version`）：
- **辅助功能授权状态（`axTrusted`）**：
  <!-- 运行 grep "startup " ~/.harness-pet/navigator.log | tail -n 1 查看 -->
  - [ ] `axTrusted=true`
  - [ ] `axTrusted=false`
- **代码签名验证**（运行 `codesign -dvv /Applications/HarnessPet.app 2>&1 | grep Authority`）：
  - 输出：

## 4. 脱敏后的 `navigator.log` 日志片段（Redacted Log Excerpt）

> **隐私安全提醒（重要）**：`~/.harness-pet/navigator.log` 中可能记录你的 **会话标题（`title="..."`）、会话/项目 UUID 或本机用户名路径**。粘贴到公开 Issue 前，**请务必将敏感对话标题、私有项目名与本机用户名替换为 `<REDACTED>`**！
>
> 快速脱敏导出最近 20 行日志示例：
> ```bash
> tail -n 20 ~/.harness-pet/navigator.log | sed -E 's/title="[^"]*"/title="<REDACTED>"/g; s#/Users/[^/[:space:]]+#/Users/<USER>#g'
> ```

```text
在此粘贴脱敏后的日志片段...
```
