import AppKit
import ApplicationServices
import Foundation

/// Navigates directly to a specific conversation / thread / session inside each Harness host app.
/// - Routes strictly by `targetHost = hostHarness ?? harness` so cross-model sessions (e.g. GLM running inside Claude Code or DSH) jump to their real host application.
/// - Antigravity: activates app + Accessibility (`AXUIElement`) lookup across all Hub windows for `/c/<conversationId>` `AXLink` (expands collapsed sidebar at most once when 0 `/c/` links exist in left 360pt, switches project filter via `antigravity://open?project=<projectId>` when filtered to another project).
/// - DeepSeek Harness: activates app + Accessibility lookup across sidebar `AXRow` / `AXOutlineRow` / `AXButton` / `AXLink` / `AXCell`.
/// - ZCode (`GLM`): activates `ZCode.app` + dedicated `AXList -> AXGroup` direct task-row `AXPress` in left 380pt (never calls `zcode://workspace/open` security modal and never recurses into child pin/archive/delete `AXButton`s).
/// - GPT / Codex / ChatGPT: opens `codex://threads/<threadId>` for `01...` local threads, or invokes `ChatGPT.app` Electron `second-instance` (`Contents/MacOS/ChatGPT "https://chatgpt.com/c/<id>"`) for non-`01...` ChatGPT/Work conversations without touching any browser, with AX sidebar fallback.
/// - Claude: opens native `claude://claude.ai/chat/<uuid>` for `chat:<uuid>` web chats, `claude://code/needs-input?session=local_...` or `claude://code/continue?session=local_...` for Desktop `local_*` sessions, and `claude://resume?session=<uuid>` for CLI UUID sessions, with AX sidebar fallback.
final class SessionNavigator {
    static let shared = SessionNavigator()

    private let navQueue = DispatchQueue(label: "com.agy.harnesspet.navigator", qos: .userInitiated)
    private let logLock = NSLock()
    private let logURL: URL

    private static let genericExactTitles: Set<String> = [
        // App & mascot names
        "antigravity",
        "gemini",
        "deepseek",
        "deepseek harness",
        "dsh",
        "zcode",
        "glm",
        "chatglm",
        "zhipu",
        "智谱",
        "智谱清言",
        "zcode / glm",
        "glm / 智谱",
        "chatgpt",
        "codex",
        "gpt",
        "openai",
        "gpt / codex",
        "gpt / chatgpt",
        "claude",
        "claude code",
        "claude desktop",
        "anthropic",
        "cuepet",
        "cue-pet",
        "harnesspet",
        // Generic fallback & welcome titles
        "antigravity 会话",
        "antigravity 对话",
        "deepseek 会话",
        "deepseek 对话",
        "dsh 会话",
        "zcode / glm 会话",
        "zcode 会话",
        "glm 会话",
        "glm / 智谱 会话",
        "gpt / codex 会话",
        "gpt / chatgpt 会话",
        "chatgpt 会话",
        "codex 会话",
        "codex 云端任务",
        "claude 会话",
        "claude 对话",
        "claude 桌面会话",
        "cuepet 已就绪",
        "多 harness 任务桌宠已就绪",
        // Generic sidebar action labels
        "new chat",
        "new thread",
        "new conversation",
        "new session",
        "new task",
        "untitled",
        "新对话",
        "新建对话",
        "新建会话",
        "新会话",
        "新任务",
    ]

    private init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".harness-pet", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.logURL = dir.appendingPathComponent("navigator.log")
    }

    var isAccessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    func logStartupStatus() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let path = Bundle.main.bundlePath
        log("startup pid=\(pid) axTrusted=\(isAccessibilityGranted) bundle=\(path)")
    }

    /// Explicitly requested from the right-click menu: opens macOS Privacy & Security -> Accessibility.
    func requestAccessibilityPermission(openSystemSettings: Bool) {
        DispatchQueue.main.async { [weak self] in
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            let trusted = AXIsProcessTrustedWithOptions(opts)
            self?.log("menu requestAccessibilityPermission trusted=\(trusted) openSettings=\(openSystemSettings)")
            if !trusted && openSystemSettings,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// Inspects the clicked or focused window of `host` on `navQueue` (never blocking the main thread)
    /// to determine which candidate completed/error session IDs are currently displayed in that window.
    /// Calls `completion` on the main thread with:
    /// - `Set<String>` when the active window authoritatively identifies its open session (e.g. Antigravity
    ///   Hub `AXWebArea` `/c/<conversationId>` URL, or specific window-title match among multiple sessions).
    ///   An empty `Set([])` means the user is viewing a *different* session, so unread sidebar completions stay safe.
    /// - `nil` when session-level disambiguation is unavailable (e.g. Accessibility not granted, single completed
    ///   session in an app with generic/LLM-summarized window title, or IDE editor window without `/c/` URL),
    ///   signaling the caller to acknowledge all eligible candidates for `host`.
    func filterVisibleCompletedSessions(
        host: HarnessKind,
        pid: pid_t?,
        clickLocation: CGPoint?,
        candidates: [HarnessState],
        completion: @escaping (Set<String>?) -> Void
    ) {
        navQueue.async { [weak self] in
            guard let self = self else { return }
            guard !candidates.isEmpty else {
                DispatchQueue.main.async { completion(Set()) }
                return
            }
            guard AXIsProcessTrusted() else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let resolvedPid: pid_t?
            if let p = pid, p > 0 {
                resolvedPid = p
            } else {
                resolvedPid = host.findRunningMainApp()?.processIdentifier
            }
            guard let appPid = resolvedPid else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let axApp = AXUIElementCreateApplication(appPid)
            var targetWin = self.resolveTargetWindow(axApp: axApp, clickLocation: clickLocation)
            if targetWin == nil && host == .antigravity {
                AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                Thread.sleep(forTimeInterval: 0.04)
                targetWin = self.resolveTargetWindow(axApp: axApp, clickLocation: clickLocation)
            }
            guard let win = targetWin else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            if host == .antigravity {
                var webAreas = self.collectAntigravityWebAreas(in: win)
                if webAreas.isEmpty {
                    AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    Thread.sleep(forTimeInterval: 0.05)
                    webAreas = self.collectAntigravityWebAreas(in: win)
                }

                let convAreas = webAreas.filter { $0.url.contains("/c/") }
                if !convAreas.isEmpty {
                    let winOrigin = self.axPoint(win)
                    let activeURLs: [String]
                    if convAreas.count > 1,
                       let loc = clickLocation,
                       loc.x >= winOrigin.x + 360,
                       let hitPane = convAreas.first(where: {
                           $0.frame.width > 40 && $0.frame.height > 40 && $0.frame.contains(loc)
                       }) {
                        activeURLs = [hitPane.url]
                    } else {
                        activeURLs = convAreas.map(\.url)
                    }

                    var matched = Set<String>()
                    for c in candidates {
                        let cid = self.cleanSessionId(c.sessionId)
                        if cid.isEmpty {
                            matched.insert(c.sessionId)
                        } else if activeURLs.contains(where: { self.matchesAntigravityURL($0, sessionId: cid) }) {
                            matched.insert(c.sessionId)
                        }
                    }
                    DispatchQueue.main.async { completion(matched) }
                    return
                }

                if webAreas.contains(where: { $0.url.contains("127.0.0.1") }) {
                    // Antigravity Hub window on home / new-chat page (no `/c/<id>` open yet):
                    // only acknowledge virtual notifications, preserving unread `/c/<id>` sidebar bubbles.
                    var matched = Set<String>()
                    for c in candidates where self.cleanSessionId(c.sessionId).isEmpty {
                        matched.insert(c.sessionId)
                    }
                    DispatchQueue.main.async { completion(matched) }
                    return
                }
            }

            // Multi-session title disambiguation when 2+ sessions completed in the same host
            if candidates.count >= 2 {
                let rawWT = self.axString(win, kAXTitleAttribute) ?? ""
                let strippedWT = self.extractSessionTitleFromWindowTitle(rawWT, for: host)
                if !strippedWT.isEmpty && !self.isGenericOrAppTitle(strippedWT, for: host) {
                    let normStripped = self.normalizeTitleForMatch(strippedWT)
                    var matched = Set<String>()
                    for c in candidates {
                        if self.cleanSessionId(c.sessionId).isEmpty {
                            matched.insert(c.sessionId)
                            continue
                        }
                        let normTarget = self.normalizeTitleForMatch(c.title)
                        if !normTarget.isEmpty && !self.isGenericOrAppTitle(normTarget, for: host) {
                            if normStripped == normTarget
                                || self.matchesWindowTitle(windowTitle: rawWT, target: c.title, for: host) {
                                matched.insert(c.sessionId)
                            }
                        }
                    }
                    if !matched.isEmpty {
                        DispatchQueue.main.async { completion(matched) }
                        return
                    }
                }
            }

            DispatchQueue.main.async { completion(nil) }
        }
    }

    private func resolveTargetWindow(axApp: AXUIElement, clickLocation: CGPoint?) -> AXUIElement? {
        var wins: [AXUIElement] = []
        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let list = winsRef as? [AXUIElement] {
            wins = list
        }

        if let loc = clickLocation, !wins.isEmpty {
            for w in wins {
                let sz = axSize(w)
                guard sz.width >= 80, sz.height >= 80 else { continue }
                let rect = CGRect(origin: axPoint(w), size: sz)
                if rect.contains(loc) {
                    return w
                }
            }
        }

        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let fw = focusedRef {
            return (fw as! AXUIElement)
        }
        var mainRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &mainRef) == .success,
           let mw = mainRef {
            return (mw as! AXUIElement)
        }
        return wins.first
    }

    private func collectAntigravityWebAreas(in win: AXUIElement) -> [(url: String, frame: CGRect)] {
        var results: [(url: String, frame: CGRect)] = []
        var queue: [AXUIElement] = [win]
        var head = 0
        while head < queue.count && head < 550 {
            let el = queue[head]; head += 1
            let role = axString(el, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" {
                let url = axURLString(el) ?? ""
                if !url.isEmpty && !url.hasPrefix("data:") {
                    let frame = CGRect(origin: axPoint(el), size: axSize(el))
                    results.append((url: url, frame: frame))
                }
                // Stop descending once we hit a Hub/content AXWebArea so we never scan thousands of chat DOM nodes
                if !url.hasPrefix("vscode-file://") {
                    continue
                }
            }
            if let children = axChildren(el) {
                queue.append(contentsOf: children)
            }
        }
        return results
    }

    private func extractSessionTitleFromWindowTitle(_ rawWindowTitle: String, for host: HarnessKind) -> String {
        let trimmed = rawWindowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isGenericOrAppTitle(trimmed, for: host) else { return "" }
        for sep in [" — ", " – ", " - "] {
            if let range = trimmed.range(of: sep, options: .backwards) {
                let suffix = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if isGenericOrAppTitle(suffix, for: host) {
                    let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    return isGenericOrAppTitle(prefix, for: host) ? "" : prefix
                }
            }
        }
        return trimmed
    }

    func openSession(
        harness: HarnessKind,
        hostHarness: HarnessKind? = nil,
        sessionId: String,
        title: String,
        phase: TaskPhase,
        projectId: String? = nil
    ) {
        let rawId = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanId = cleanSessionId(rawId)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanProjectId = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)

        let targetHost: HarnessKind
        if let explicitHost = hostHarness {
            targetHost = explicitHost
        } else if harness == .glm {
            if cleanId.hasPrefix("session-") {
                targetHost = .dsh
            } else if cleanId.hasPrefix("local_") {
                targetHost = .claude
            } else {
                targetHost = .glm
            }
        } else {
            targetHost = harness
        }

        log("openSession persona=\(harness.rawValue) host=\(targetHost.rawValue) id=\(cleanId) rawId=\(rawId) title=\"\(cleanTitle)\" phase=\(phase.rawValue) project=\(cleanProjectId ?? "") axTrusted=\(isAccessibilityGranted)")

        let isVirtualSessionId = rawId == "startup-ready" || rawId.hasPrefix("sim-") || rawId == "default"
        let hasSpecificTitle = !cleanTitle.isEmpty && !isGenericOrAppTitle(cleanTitle, for: targetHost)
        if isVirtualSessionId || (cleanId.isEmpty && !hasSpecificTitle) {
            activateAppOnly(targetHost)
            return
        }

        switch targetHost {
        case .antigravity:
            activateAppOnly(.antigravity)
            if !cleanId.isEmpty || hasSpecificTitle {
                navigateAntigravitySession(sessionId: cleanId, title: cleanTitle, projectId: cleanProjectId)
            }

        case .dsh:
            activateAppOnly(.dsh)
            if !cleanId.isEmpty || hasSpecificTitle {
                navigateDSHSession(sessionId: cleanId, title: cleanTitle)
            }

        case .glm:
            // Dedicated ZCode jump — NEVER invoke `zcode://workspace/open` (triggers synchronous blocking modal).
            let strippedId = cleanId.hasPrefix("sess_") ? String(cleanId.dropFirst(5)) : cleanId
            activateAppOnly(.glm)
            if !strippedId.isEmpty || hasSpecificTitle {
                navigateZCodeSession(strippedId: strippedId, rawSessionId: cleanId, title: cleanTitle)
            }

        case .gpt:
            handleGPTSession(cleanId: cleanId, cleanTitle: cleanTitle, hasSpecificTitle: hasSpecificTitle, projectId: cleanProjectId)

        case .claude:
            handleClaudeSession(cleanId: cleanId, cleanTitle: cleanTitle, phase: phase, hasSpecificTitle: hasSpecificTitle)
        }
    }

    // MARK: - Host-Specific Dispatchers (Claude & GPT/ChatGPT)

    private func handleClaudeSession(cleanId: String, cleanTitle: String, phase: TaskPhase, hasSpecificTitle: Bool) {
        if cleanId.hasPrefix("chat:") {
            let rawChatId = String(cleanId.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawChatId.isEmpty,
               let url = URL(string: "claude://claude.ai/chat/\(urlEncode(rawChatId))") {
                openDeepLink(url) { [weak self] ok in
                    self?.log("claude chat deepLink \(url.absoluteString) ok=\(ok)")
                    if !ok {
                        self?.activateAppOnly(.claude)
                        if !rawChatId.isEmpty || hasSpecificTitle {
                            self?.navigateGPTSession(harness: .claude, sessionId: rawChatId, title: cleanTitle)
                        }
                    }
                }
                return
            }
            activateAppOnly(.claude)
            if hasSpecificTitle {
                navigateGPTSession(harness: .claude, sessionId: "", title: cleanTitle)
            }
            return
        }

        if cleanId == "claude-chat" {
            activateAppOnly(.claude)
            if hasSpecificTitle {
                navigateGPTSession(harness: .claude, sessionId: "", title: cleanTitle)
            }
            return
        }

        if let url = buildClaudeDeepLink(sessionId: cleanId, phase: phase) {
            openDeepLink(url) { [weak self] ok in
                self?.log("claude deepLink \(url.absoluteString) ok=\(ok)")
                if !ok {
                    self?.activateAppOnly(.claude)
                    if !cleanId.isEmpty || hasSpecificTitle {
                        self?.navigateGPTSession(harness: .claude, sessionId: cleanId, title: cleanTitle)
                    }
                }
            }
            return
        }

        activateAppOnly(.claude)
        if !cleanId.isEmpty || hasSpecificTitle {
            navigateGPTSession(harness: .claude, sessionId: cleanId, title: cleanTitle)
        }
    }

    private func handleGPTSession(cleanId: String, cleanTitle: String, hasSpecificTitle: Bool, projectId: String? = nil) {
        // 0) Codex cloud (`hostId=durable`) threads: try `codex://threads/<id>?hostId=durable` (NOT `chatgpt.com/c/<id>`!).
        //    Note: upstream docs guarantee `codex://threads/<id>` for local threads; `hostId=durable` desktop routing
        //    remains a best-effort deep link (falls back cleanly to activating the app + AX title match if rejected).
        if !cleanId.isEmpty && projectId == "durable",
           let url = URL(string: "codex://threads/\(cleanId)?hostId=durable") {
            openDeepLink(url) { [weak self] ok in
                self?.log("gpt cloud deepLink \(url.absoluteString) ok=\(ok)")
                if !ok {
                    self?.activateAppOnly(.gpt)
                    if hasSpecificTitle {
                        self?.navigateGPTSession(harness: .gpt, sessionId: cleanId, title: cleanTitle)
                    }
                }
            }
            return
        }

        // 1) Local Codex UUIDv7 threads (`01...`) support `codex://threads/<id>` directly.
        if !cleanId.isEmpty && cleanId.hasPrefix("01"),
           let url = URL(string: "codex://threads/\(cleanId)") {
            openDeepLink(url) { [weak self] ok in
                self?.log("gpt deepLink \(url.absoluteString) ok=\(ok)")
                if !ok {
                    self?.activateAppOnly(.gpt)
                    if !cleanId.isEmpty || hasSpecificTitle {
                        self?.navigateGPTSession(harness: .gpt, sessionId: cleanId, title: cleanTitle)
                    }
                }
            }
            return
        }

        // 2) Non-`01...` ChatGPT / Work conversations (e.g. `6b...`, matching `^[A-Za-z0-9-]{16,}$`):
        // Never pass `https://chatgpt.com/c/...` to LaunchServices `NSWorkspace.open` (`accepts=False` on ChatGPT.app).
        // Instead, invoke `ChatGPT.app`'s Electron `second-instance` handler directly inside `ChatGPT.app`.
        if isValidChatGPTConversationId(cleanId) {
            let running = NSWorkspace.shared.runningApplications
            let runningMain = HarnessKind.gpt.findRunningMainApp(in: running)

            // Note: Unified ChatGPT Desktop (`ChatGPT.app`) uses `CFBundleIdentifier = com.openai.codex`
            // while its executable is `Contents/MacOS/ChatGPT`! Detect `ChatGPT.app` by checking its bundle executable.
            let isChatGPTBundle: (NSRunningApplication) -> Bool = { app in
                if app.bundleIdentifier?.lowercased() == "com.openai.chat" { return true }
                if let url = app.bundleURL,
                   FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("Contents/MacOS/ChatGPT").path) {
                    return true
                }
                return app.executableURL?.lastPathComponent == "ChatGPT"
            }

            let runningChatApp = running.first(where: {
                !$0.isTerminated && !HarnessKind.isHelperProcess(bundleId: $0.bundleIdentifier, name: $0.localizedName, bundleURL: $0.bundleURL, executableURL: $0.executableURL)
                    && isChatGPTBundle($0) && $0.activationPolicy == .regular
            }) ?? running.first(where: {
                !$0.isTerminated && !HarnessKind.isHelperProcess(bundleId: $0.bundleIdentifier, name: $0.localizedName, bundleURL: $0.bundleURL, executableURL: $0.executableURL)
                    && isChatGPTBundle($0)
            })

            // If user is running standalone Codex.app (`Contents/MacOS/Codex`) without ChatGPT.app, use AX sidebar fallback.
            if runningChatApp == nil, let main = runningMain, !isChatGPTBundle(main) {
                activateAppOnly(.gpt)
                navigateGPTSession(harness: .gpt, sessionId: cleanId, title: cleanTitle)
                return
            }

            let appURL: URL
            if let chatBundleURL = runningChatApp?.bundleURL {
                appURL = chatBundleURL
            } else if let mainURL = runningMain?.bundleURL,
                      FileManager.default.isExecutableFile(atPath: mainURL.appendingPathComponent("Contents/MacOS/ChatGPT").path) {
                appURL = mainURL
            } else {
                appURL = URL(fileURLWithPath: "/Applications/ChatGPT.app")
            }

            let execURL = appURL.appendingPathComponent("Contents/MacOS/ChatGPT")
            if FileManager.default.isExecutableFile(atPath: execURL.path) {
                let targetArg = "https://chatgpt.com/c/\(cleanId)"
                if let chatApp = runningChatApp {
                    activateRunningApp(chatApp)
                    navQueue.async { [weak self] in
                        guard let self = self else { return }
                        let proc = Process()
                        proc.executableURL = execURL
                        proc.arguments = [targetArg]
                        proc.standardOutput = FileHandle.nullDevice
                        proc.standardError = FileHandle.nullDevice
                        do {
                            try proc.run()
                            proc.waitUntilExit()
                            let ok = (proc.terminationStatus == 0)
                            self.log("gpt second-instance \(targetArg) status=\(proc.terminationStatus) ok=\(ok)")
                            if !ok {
                                self.navigateGPTSession(harness: .gpt, sessionId: cleanId, title: cleanTitle)
                            }
                        } catch {
                            self.log("gpt second-instance failed err=\(error.localizedDescription)")
                            self.navigateGPTSession(harness: .gpt, sessionId: cleanId, title: cleanTitle)
                        }
                    }
                    return
                } else {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = true
                    cfg.arguments = [targetArg]
                    NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { [weak self] app, err in
                        let ok = (err == nil && app != nil)
                        self?.log("gpt openApplication with arg \(targetArg) ok=\(ok)")
                        if !ok {
                            self?.activateAppOnly(.gpt)
                            self?.navigateGPTSession(harness: .gpt, sessionId: cleanId, title: cleanTitle)
                        }
                    }
                    return
                }
            }
        }

        activateAppOnly(.gpt)
        if !cleanId.isEmpty || hasSpecificTitle {
            navigateGPTSession(harness: .gpt, sessionId: cleanId, title: cleanTitle)
        }
    }

    private func isValidChatGPTConversationId(_ id: String) -> Bool {
        guard !id.hasPrefix("01"), id.count >= 16 else { return false }
        for scalar in id.unicodeScalars {
            let v = scalar.value
            let isUpper = (0x41...0x5A).contains(v)
            let isLower = (0x61...0x7A).contains(v)
            let isDigit = (0x30...0x39).contains(v)
            let isHyphen = (v == 0x2D)
            if !(isUpper || isLower || isDigit || isHyphen) {
                return false
            }
        }
        return true
    }

    private func buildClaudeDeepLink(sessionId: String, phase: TaskPhase) -> URL? {
        if !sessionId.isEmpty && sessionId != "claude-desktop" {
            // Claude Desktop validates `^local_[A-Za-z0-9-]{1,64}$` for /code/continue & /code/needs-input
            if sessionId.hasPrefix("local_") {
                let route = phase.isUrgentAttention
                    ? "claude://code/needs-input?session=\(urlEncode(sessionId))"
                    : "claude://code/continue?session=\(urlEncode(sessionId))"
                return URL(string: route)
            }
            // Claude Code CLI UUID sessions use `claude://resume?session=<uuid>`
            if UUID(uuidString: sessionId) != nil {
                return URL(string: "claude://resume?session=\(urlEncode(sessionId))")
            }
        }
        if phase.isUrgentAttention {
            return URL(string: "claude://code/needs-input")
        }
        return nil
    }

    private func openDeepLink(_ url: URL, completion: @escaping (Bool) -> Void) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.open(url, configuration: cfg) { app, err in
            completion(err == nil && app != nil)
        }
    }

    func activateAppOnly(_ harness: HarnessKind) {
        let running = NSWorkspace.shared.runningApplications
        if let app = harness.findRunningMainApp(in: running) {
            activateRunningApp(app)
            return
        }
        for name in harness.appBundleNames {
            let url = URL(fileURLWithPath: "/Applications/\(name).app")
            if FileManager.default.fileExists(atPath: url.path) {
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                return
            }
        }
    }

    private func activateRunningApp(_ app: NSRunningApplication) {
        if app.isHidden {
            app.unhide()
        }
        app.activate(options: [.activateAllWindows])
        // Electron apps (such as ZCode.app) hide their BrowserWindow instead of quitting on Cmd+W / close;
        // if no normal on-screen window exists for this PID, send a standard reopen event via openApplication.
        if !hasVisibleNormalWindow(pid: app.processIdentifier), let bundleURL = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: cfg)
        }
    }

    private func hasVisibleNormalWindow(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return true
        }
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int ?? -1) == 0,
                  let wPid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  wPid == pid,
                  let bounds = w[kCGWindowBounds as String] as? [String: Any],
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue,
                  width >= 80, height >= 80 else {
                continue
            }
            return true
        }
        return false
    }

    // MARK: - Antigravity Exact Session Jump (/c/<uuid> AXLink + Single Sidebar Toggle + Cross-Project View Switch)

    private func navigateAntigravitySession(sessionId: String, title: String, projectId: String?) {
        navQueue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self else { return }
            var didToggleSidebar = false
            var didSwitchProject = false
            let delays: [TimeInterval] = [0.0, 0.18, 0.30]
            for (attempt, wait) in delays.enumerated() {
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                if self.attemptAntigravityJump(
                    sessionId: sessionId,
                    title: title,
                    projectId: projectId,
                    attempt: attempt,
                    didToggleSidebar: &didToggleSidebar,
                    didSwitchProject: &didSwitchProject
                ) {
                    return
                }
            }
            self.log("antigravity jump FAILED after retries id=\(sessionId) project=\(projectId ?? "") title=\"\(title)\"")
        }
    }

    private func attemptAntigravityJump(
        sessionId: String,
        title: String,
        projectId: String?,
        attempt: Int,
        didToggleSidebar: inout Bool,
        didSwitchProject: inout Bool
    ) -> Bool {
        guard let app = HarnessKind.antigravity.findRunningMainApp() else {
            log("antigravity attempt=\(attempt): app not running")
            return false
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var winsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef)
        guard status == .success, let wins = winsRef as? [AXUIElement], !wins.isEmpty else {
            log("antigravity attempt=\(attempt): AXWindows err=\(status.rawValue) axTrusted=\(AXIsProcessTrusted())")
            return status == .apiDisabled
        }

        var hubPairs = collectAntigravityHubPairs(in: wins)

        // 1) Check if any window is ALREADY displaying this exact sessionId
        if !sessionId.isEmpty {
            for (w, hub) in hubPairs {
                if let urlStr = axURLString(hub), matchesAntigravityURL(urlStr, sessionId: sessionId) {
                    AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                    log("antigravity attempt=\(attempt): already open in window, raised (\(urlStr))")
                    return true
                }
            }
        }

        // 2) Search every Hub window's sidebar for exact /c/<sessionId> AXLink (or strict title fallback)
        for (w, hub) in hubPairs {
            if pressAntigravityLink(in: hub, win: w, sessionId: sessionId, title: title) {
                log("antigravity attempt=\(attempt): pressed sidebar link id=\(sessionId)")
                return true
            }
        }

        // 3) ONLY click "Toggle Sidebar" when `attempt == 0` AND zero `/c/` conversation AXLinks exist in `x < winOrigin.x + 360`
        if attempt == 0 && !didToggleSidebar {
            let hasAnySidebarLinks = hubPairs.contains { pair in
                hasAnyAntigravityConversationLink(in: pair.hub, win: pair.win)
            }
            if !hasAnySidebarLinks,
               let firstPair = hubPairs.first,
               let toggleBtn = findButton(in: firstPair.hub, matching: "Toggle Sidebar") {
                didToggleSidebar = true
                log("antigravity attempt=0: expanding collapsed sidebar (0 /c/ links in left 360pt)")
                AXUIElementPerformAction(toggleBtn, kAXPressAction as CFString)
                Thread.sleep(forTimeInterval: 0.25)
                if pressAntigravityLink(in: firstPair.hub, win: firstPair.win, sessionId: sessionId, title: title) {
                    log("antigravity attempt=0: pressed link after expanding sidebar")
                    return true
                }
            }
        }

        // 4) Cross-project view switch: if not found on attempt == 0 because window is filtered to another project
        if attempt == 0 && !didSwitchProject,
           let pid = projectId, !pid.isEmpty,
           let projURL = URL(string: "antigravity://open?project=\(urlEncode(pid))") {
            didSwitchProject = true
            log("antigravity attempt=0: switching project filter via \(projURL.absoluteString)")
            let sem = DispatchSemaphore(value: 0)
            openDeepLink(projURL) { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 0.6)
            Thread.sleep(forTimeInterval: 0.38)

            var refreshedWinsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &refreshedWinsRef) == .success,
               let refreshedWins = refreshedWinsRef as? [AXUIElement], !refreshedWins.isEmpty {
                let refreshedPairs = collectAntigravityHubPairs(in: refreshedWins)
                if !refreshedPairs.isEmpty {
                    hubPairs = refreshedPairs
                }
            }

            for (w, hub) in hubPairs {
                if !sessionId.isEmpty, let urlStr = axURLString(hub), matchesAntigravityURL(urlStr, sessionId: sessionId) {
                    AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                    log("antigravity attempt=0: already on session after project switch")
                    return true
                }
                if pressAntigravityLink(in: hub, win: w, sessionId: sessionId, title: title) {
                    log("antigravity attempt=0: pressed sidebar link after project switch project=\(pid)")
                    return true
                }
            }

            if !didToggleSidebar {
                let hasLinksAfterSwitch = hubPairs.contains { hasAnyAntigravityConversationLink(in: $0.hub, win: $0.win) }
                if !hasLinksAfterSwitch,
                   let firstPair = hubPairs.first,
                   let toggleBtn = findButton(in: firstPair.hub, matching: "Toggle Sidebar") {
                    didToggleSidebar = true
                    log("antigravity attempt=0: expanding collapsed sidebar after project switch")
                    AXUIElementPerformAction(toggleBtn, kAXPressAction as CFString)
                    Thread.sleep(forTimeInterval: 0.25)
                    if pressAntigravityLink(in: firstPair.hub, win: firstPair.win, sessionId: sessionId, title: title) {
                        log("antigravity attempt=0: pressed link after project switch + sidebar expand")
                        return true
                    }
                }
            }
        }

        // 5) Fallback: raise any window whose title strictly matches the specific session title
        if !title.isEmpty {
            for w in wins {
                if let wt = axString(w, kAXTitleAttribute),
                   matchesWindowTitle(windowTitle: wt, target: title, for: .antigravity) {
                    AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                    log("antigravity attempt=\(attempt): raised window by title=\"\(wt)\"")
                    return true
                }
            }
        }

        log("antigravity attempt=\(attempt): link not found (wins=\(wins.count) hubs=\(hubPairs.count))")
        return false
    }

    private func collectAntigravityHubPairs(in wins: [AXUIElement]) -> [(win: AXUIElement, hub: AXUIElement)] {
        var hubPairs: [(win: AXUIElement, hub: AXUIElement)] = []
        for w in wins {
            if let hub = findAntigravityHubWebArea(in: w) {
                hubPairs.append((w, hub))
            }
        }
        return hubPairs
    }

    private func hasAnyAntigravityConversationLink(in hub: AXUIElement, win: AXUIElement) -> Bool {
        let winOrigin = axPoint(win)
        var queue: [(AXUIElement, Int)] = [(hub, 0)]
        var head = 0
        while head < queue.count && head < 2000 {
            let (el, depth) = queue[head]; head += 1
            let pos = axPoint(el)
            if depth >= 3 && pos != .zero && pos.x >= winOrigin.x + 360 { continue }

            if (axString(el, kAXRoleAttribute) ?? "") == "AXLink" {
                if pos != .zero && pos.x < winOrigin.x + 360,
                   let urlStr = axURLString(el), urlStr.contains("/c/") {
                    let sz = axSize(el)
                    if sz == .zero || (sz.width > 2 && sz.height > 2) {
                        return true
                    }
                }
            }

            if depth < 30, let children = axChildren(el) {
                for c in children { queue.append((c, depth + 1)) }
            }
        }
        return false
    }

    private func matchesAntigravityURL(_ urlStr: String, sessionId: String) -> Bool {
        urlStr.hasSuffix("/c/\(sessionId)")
            || urlStr.contains("/c/\(sessionId)?")
            || urlStr.contains("/c/\(sessionId)#")
            || urlStr.contains("/c/\(sessionId)/")
    }

    private func findAntigravityHubWebArea(in win: AXUIElement) -> AXUIElement? {
        var queue: [AXUIElement] = [win]
        var head = 0
        var fallbackArea: AXUIElement?
        while head < queue.count && head < 450 {
            let el = queue[head]; head += 1
            let role = axString(el, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" {
                let title = axString(el, kAXTitleAttribute) ?? ""
                let url = axURLString(el) ?? ""
                if title.contains("Antigravity") || url.contains("127.0.0.1") || url.contains("/c/") {
                    return el
                }
                if fallbackArea == nil && !url.hasPrefix("data:") {
                    fallbackArea = el
                }
                continue // Do not descend into embedded browser webviews
            }
            if let children = axChildren(el) {
                queue.append(contentsOf: children)
            }
        }
        return fallbackArea
    }

    private func pressAntigravityLink(in hub: AXUIElement, win: AXUIElement, sessionId: String, title: String) -> Bool {
        let winOrigin = axPoint(win)
        var queue: [(AXUIElement, Int)] = [(hub, 0)]
        var head = 0
        var titleFallback: AXUIElement?

        while head < queue.count && head < 2500 {
            let (el, depth) = queue[head]; head += 1
            let pos = axPoint(el)
            // Keep BFS focused on the left sidebar (allow generous 520pt width and never prune zero-origin containers)
            if depth >= 3 && pos != .zero && pos.x > winOrigin.x + 520 { continue }

            let role = axString(el, kAXRoleAttribute) ?? ""
            if role == "AXLink" {
                if !sessionId.isEmpty, let urlStr = axURLString(el),
                   matchesAntigravityURL(urlStr, sessionId: sessionId) || urlStr.contains(sessionId) {
                    return scrollAndPress(el, in: win, verifyHub: hub, expectedSessionId: sessionId)
                }
                if titleFallback == nil && !title.isEmpty {
                    let linkText = combinedText(el)
                    if !linkText.isEmpty && matchesSessionTitle(candidate: linkText, target: title, for: .antigravity) {
                        titleFallback = el
                    }
                }
            }

            if depth < 30, let children = axChildren(el) {
                for c in children { queue.append((c, depth + 1)) }
            }
        }

        if let link = titleFallback {
            return scrollAndPress(link, in: win, verifyHub: hub, expectedSessionId: sessionId)
        }
        return false
    }

    private func scrollAndPress(_ link: AXUIElement, in win: AXUIElement, verifyHub: AXUIElement, expectedSessionId: String) -> Bool {
        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        _ = AXUIElementPerformAction(link, "AXScrollToVisible" as CFString)
        Thread.sleep(forTimeInterval: 0.04)
        let err = AXUIElementPerformAction(link, kAXPressAction as CFString)
        if err != .success {
            _ = performPress(link)
        }
        if !expectedSessionId.isEmpty {
            Thread.sleep(forTimeInterval: 0.14)
            if let curURL = axURLString(verifyHub), curURL.contains(expectedSessionId) {
                return true
            }
            // Retry press once in case first press only scrolled/focused the sidebar
            _ = AXUIElementPerformAction(link, kAXPressAction as CFString)
        }
        return err == .success
    }

    // MARK: - ZCode Dedicated Session Jump (AXList -> direct AXGroup task row press; NO recursive child button press)

    private func navigateZCodeSession(strippedId: String, rawSessionId: String, title: String) {
        guard AXIsProcessTrusted() else {
            log("glm jump: skipped (axTrusted=false)")
            return
        }
        navQueue.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self = self else { return }
            var didToggleSidebar = false
            let delays: [TimeInterval] = [0.0, 0.22, 0.30]
            for (attempt, wait) in delays.enumerated() {
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                if self.attemptZCodeJump(
                    strippedId: strippedId,
                    rawSessionId: rawSessionId,
                    title: title,
                    attempt: attempt,
                    didToggleSidebar: &didToggleSidebar
                ) {
                    return
                }
            }
            self.log("glm jump FAILED id=\(strippedId) title=\"\(title)\"")
        }
    }

    private func attemptZCodeJump(
        strippedId: String,
        rawSessionId: String,
        title: String,
        attempt: Int,
        didToggleSidebar: inout Bool
    ) -> Bool {
        guard let app = HarnessKind.glm.findRunningMainApp() else {
            log("glm attempt=\(attempt): app not running")
            return false
        }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var winsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef)
        guard status == .success, let wins = winsRef as? [AXUIElement], !wins.isEmpty else {
            log("glm attempt=\(attempt): AXWindows err=\(status.rawValue) axTrusted=\(AXIsProcessTrusted())")
            return status == .apiDisabled
        }

        // Strict window-title check (never short-circuits on "ZCode" or generic "ZCode / GLM 会话")
        for w in wins {
            if !title.isEmpty, let wt = axString(w, kAXTitleAttribute),
               matchesWindowTitle(windowTitle: wt, target: title, for: .glm) {
                AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                log("glm attempt=\(attempt): already on session window title=\"\(wt)\"")
                return true
            }
        }

        let firstScan = scanAndPressZCodeSidebar(in: wins, strippedId: strippedId, rawSessionId: rawSessionId, title: title, attempt: attempt)
        if firstScan.pressed {
            return true
        }

        // If no AXList is visible in the left sidebar on attempt == 0, click sidebar toggle button once and retry
        if attempt == 0 && !didToggleSidebar && !firstScan.foundVisibleList {
            for mainWin in wins {
                if let toggleBtn = findZCodeSidebarToggleButton(in: mainWin) {
                    didToggleSidebar = true
                    log("glm attempt=0: expanding collapsed sidebar via toggle button")
                    AXUIElementPerformAction(toggleBtn, kAXPressAction as CFString)
                    Thread.sleep(forTimeInterval: 0.25)
                    let retryScan = scanAndPressZCodeSidebar(
                        in: wins,
                        strippedId: strippedId,
                        rawSessionId: rawSessionId,
                        title: title,
                        attempt: attempt
                    )
                    if retryScan.pressed {
                        return true
                    }
                    break
                }
            }
        }

        return false
    }

    private func scanAndPressZCodeSidebar(
        in wins: [AXUIElement],
        strippedId: String,
        rawSessionId: String,
        title: String,
        attempt: Int
    ) -> (pressed: Bool, foundVisibleList: Bool) {
        var foundVisibleList = false

        for mainWin in wins {
            let winOrigin = axPoint(mainWin)
            var queue: [(AXUIElement, Int)] = [(mainWin, 0)]
            var head = 0
            var sidebarLists: [AXUIElement] = []
            var fallbackRows: [AXUIElement] = []

            while head < queue.count && head < 2600 {
                let (el, depth) = queue[head]; head += 1
                let pos = axPoint(el)
                if depth >= 3 && pos != .zero && pos.x >= winOrigin.x + 380 { continue }

                let role = axString(el, kAXRoleAttribute) ?? ""
                if role == "AXList" {
                    let sz = axSize(el)
                    let isVisibleInSidebar = (pos == .zero || (pos.x >= winOrigin.x - 20 && pos.x < winOrigin.x + 380))
                        && (sz == .zero || (sz.width > 20 && sz.height > 20))
                    if isVisibleInSidebar {
                        foundVisibleList = true
                        sidebarLists.append(el)
                    }
                } else if role == "AXRow" || role == "AXOutlineRow" || role == "AXLink" {
                    if pos == .zero || pos.x < winOrigin.x + 380 {
                        fallbackRows.append(el)
                    }
                }

                if depth < 28, let children = axChildren(el) {
                    for c in children { queue.append((c, depth + 1)) }
                }
            }

            // 1) Primary path: inspect direct child AXGroup rows (and AXRow/AXLink children) of each sidebar AXList
            var titleFallbackRow: AXUIElement?
            var titleFallbackLabel = ""

            for listEl in sidebarLists {
                guard let children = axChildren(listEl) else { continue }
                for child in children {
                    let childRole = axString(child, kAXRoleAttribute) ?? ""
                    guard childRole == "AXGroup" || childRole == "AXRow" || childRole == "AXLink" || childRole == "AXOutlineRow" else {
                        continue
                    }
                    if matchesZCodeIdentifier(child, strippedId: strippedId, rawSessionId: rawSessionId) {
                        if pressZCodeRowDirectly(child, in: mainWin) {
                            log("glm attempt=\(attempt): pressed AXList child \(childRole) by id=\(strippedId)")
                            return (true, foundVisibleList)
                        }
                    }
                    if titleFallbackRow == nil && !title.isEmpty {
                        let rowText = zcodeRowText(child)
                        if !rowText.isEmpty && matchesSessionTitle(candidate: rowText, target: title, for: .glm) {
                            titleFallbackRow = child
                            titleFallbackLabel = rowText
                        }
                    }
                }
            }

            if let rowEl = titleFallbackRow {
                if pressZCodeRowDirectly(rowEl, in: mainWin) {
                    log("glm attempt=\(attempt): pressed AXList row txt=\"\(titleFallbackLabel.truncated(40))\"")
                    return (true, foundVisibleList)
                }
            }

            // 2) Fallback path: AXRow / AXOutlineRow / AXLink in left sidebar (still pressed directly, never recursing into child AXButtons!)
            var fallbackTitleEl: AXUIElement?
            var fallbackTitleText = ""
            for rowEl in fallbackRows {
                if matchesZCodeIdentifier(rowEl, strippedId: strippedId, rawSessionId: rawSessionId) {
                    if pressZCodeRowDirectly(rowEl, in: mainWin) {
                        log("glm attempt=\(attempt): pressed fallback row by id=\(strippedId)")
                        return (true, foundVisibleList)
                    }
                }
                if fallbackTitleEl == nil && !title.isEmpty {
                    let rowText = zcodeRowText(rowEl)
                    if !rowText.isEmpty && matchesSessionTitle(candidate: rowText, target: title, for: .glm) {
                        fallbackTitleEl = rowEl
                        fallbackTitleText = rowText
                    }
                }
            }

            if let rowEl = fallbackTitleEl {
                if pressZCodeRowDirectly(rowEl, in: mainWin) {
                    log("glm attempt=\(attempt): pressed fallback row txt=\"\(fallbackTitleText.truncated(40))\"")
                    return (true, foundVisibleList)
                }
            }
        }

        return (false, foundVisibleList)
    }

    /// Performs `AXScrollToVisible` and direct `kAXPressAction` on the ZCode task row WITHOUT recursing into child pin/archive/delete `AXButton`s.
    private func pressZCodeRowDirectly(_ rowEl: AXUIElement, in mainWin: AXUIElement) -> Bool {
        AXUIElementPerformAction(mainWin, kAXRaiseAction as CFString)
        _ = AXUIElementPerformAction(rowEl, "AXScrollToVisible" as CFString)
        Thread.sleep(forTimeInterval: 0.03)

        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(rowEl, kAXSelectedAttribute as CFString, &settable) == .success && settable.boolValue {
            _ = AXUIElementSetAttributeValue(rowEl, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        }

        let err = AXUIElementPerformAction(rowEl, kAXPressAction as CFString)
        return err == .success
    }

    private func matchesZCodeIdentifier(_ el: AXUIElement, strippedId: String, rawSessionId: String, depth: Int = 0) -> Bool {
        guard !strippedId.isEmpty || !rawSessionId.isEmpty else { return false }
        let candidates = [
            axURLString(el) ?? "",
            axString(el, "AXDOMIdentifier") ?? "",
            axString(el, kAXHelpAttribute) ?? "",
        ]
        for s in candidates where !s.isEmpty {
            if !strippedId.isEmpty && s.contains(strippedId) { return true }
            if !rawSessionId.isEmpty && s.contains(rawSessionId) { return true }
        }
        if depth < 2, let children = axChildren(el) {
            for c in children.prefix(8) {
                if (axString(c, kAXRoleAttribute) ?? "") == "AXButton" { continue }
                if matchesZCodeIdentifier(c, strippedId: strippedId, rawSessionId: rawSessionId, depth: depth + 1) {
                    return true
                }
            }
        }
        return false
    }

    /// Extracts task title text from a ZCode `AXGroup` row while excluding child hover action `AXButton`s (pin / archive / delete).
    private func zcodeRowText(_ el: AXUIElement, depth: Int = 0) -> String {
        if depth > 0 && (axString(el, kAXRoleAttribute) ?? "") == "AXButton" {
            return ""
        }
        var parts: [String] = []
        for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            if let s = axString(el, attr)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                parts.append(s)
            }
        }
        if depth < 4, let children = axChildren(el) {
            for c in children.prefix(10) {
                let sub = zcodeRowText(c, depth: depth + 1)
                if !sub.isEmpty {
                    parts.append(sub)
                }
            }
        }
        return parts.joined(separator: " ")
    }

    private func findZCodeSidebarToggleButton(in mainWin: AXUIElement) -> AXUIElement? {
        let winOrigin = axPoint(mainWin)
        let keywords = [
            "togglesidebar",
            "toggle-sidebar",
            "toggle sidebar",
            "sidebar",
            "侧边栏",
            "侧栏",
            "panel-left",
            "panelleft",
        ]
        let windowControlSubroles: Set<String> = [
            "AXCloseButton",
            "AXMinimizeButton",
            "AXZoomButton",
            "AXFullScreenButton",
        ]

        var queue: [(AXUIElement, Int)] = [(mainWin, 0)]
        var head = 0
        var topLeftIconFallback: AXUIElement?

        while head < queue.count && head < 600 {
            let (el, depth) = queue[head]; head += 1
            let pos = axPoint(el)
            if depth >= 3 && pos != .zero && (pos.x > winOrigin.x + 380 || pos.y > winOrigin.y + 160) {
                continue
            }

            let role = axString(el, kAXRoleAttribute) ?? ""
            if role == "AXButton" || role == "AXCheckBox" {
                let subrole = axString(el, kAXSubroleAttribute) ?? ""
                if !windowControlSubroles.contains(subrole) {
                    let meta = [
                        axString(el, "AXDOMIdentifier") ?? "",
                        axString(el, kAXTitleAttribute) ?? "",
                        axString(el, kAXDescriptionAttribute) ?? "",
                        axString(el, kAXHelpAttribute) ?? "",
                        combinedText(el),
                    ].joined(separator: " ").lowercased()

                    if keywords.contains(where: { meta.contains($0) }) {
                        return el
                    }

                    if topLeftIconFallback == nil,
                       pos != .zero,
                       pos.x >= winOrigin.x + 68 && pos.x <= winOrigin.x + 180,
                       pos.y >= winOrigin.y && pos.y <= winOrigin.y + 58,
                       meta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        topLeftIconFallback = el
                    }
                }
            }

            if depth < 18, let children = axChildren(el) {
                for c in children { queue.append((c, depth + 1)) }
            }
        }
        return topLeftIconFallback
    }

    // MARK: - DeepSeek Harness Exact Session Jump (AXOutline -> AXRow / AXButton / AXLink)

    private func navigateDSHSession(sessionId: String, title: String) {
        navQueue.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self = self else { return }
            let delays: [TimeInterval] = [0.0, 0.20]
            for (attempt, wait) in delays.enumerated() {
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                if self.attemptDSHJump(sessionId: sessionId, title: title, attempt: attempt) {
                    return
                }
            }
            self.log("dsh jump FAILED id=\(sessionId) title=\"\(title)\"")
        }
    }

    private func attemptDSHJump(sessionId: String, title: String, attempt: Int) -> Bool {
        guard let app = HarnessKind.dsh.findRunningMainApp() else { return false }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var winsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef)
        guard status == .success, let wins = winsRef as? [AXUIElement], !wins.isEmpty else {
            log("dsh attempt=\(attempt): AXWindows err=\(status.rawValue) axTrusted=\(AXIsProcessTrusted())")
            return status == .apiDisabled
        }

        for w in wins {
            if !title.isEmpty, let wt = axString(w, kAXTitleAttribute),
               matchesWindowTitle(windowTitle: wt, target: title, for: .dsh) {
                AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                log("dsh attempt=\(attempt): already on session window title=\"\(wt)\"")
                return true
            }
        }

        let strippedUUID = sessionId.hasPrefix("session-") ? String(sessionId.dropFirst(8)) : sessionId

        for mainWin in wins {
            let winOrigin = axPoint(mainWin)
            var queue: [(AXUIElement, Int)] = [(mainWin, 0)]
            var head = 0
            while head < queue.count && head < 2500 {
                let (el, depth) = queue[head]; head += 1
                let pos = axPoint(el)
                if depth > 6 && pos != .zero && pos.x > winOrigin.x + 480 { continue }

                let role = axString(el, kAXRoleAttribute) ?? ""
                if role == "AXRow" || role == "AXOutlineRow" || role == "AXButton" || role == "AXLink" || role == "AXCell" {
                    let txt = combinedText(el)
                    let matchedByTitle = !title.isEmpty && matchesSessionTitle(candidate: txt, target: title, for: .dsh)
                    let urlOrDom = "\(axURLString(el) ?? "") \(axString(el, "AXDOMIdentifier") ?? "")"
                    let matchedByURL = !sessionId.isEmpty && (
                        urlOrDom.contains(sessionId)
                        || (!strippedUUID.isEmpty && urlOrDom.contains(strippedUUID))
                    )
                    if matchedByURL || matchedByTitle {
                        AXUIElementPerformAction(mainWin, kAXRaiseAction as CFString)
                        if performPress(el) {
                            log("dsh attempt=\(attempt): selected/pressed \(role) txt=\"\(txt.truncated(40))\"")
                            return true
                        }
                    }
                }
                if depth < 28, let children = axChildren(el) {
                    for c in children { queue.append((c, depth + 1)) }
                }
            }
        }
        return false
    }

    // MARK: - ChatGPT / Codex / Claude Desktop Sidebar AX Fallback

    private func navigateGPTSession(harness: HarnessKind = .gpt, sessionId: String, title: String) {
        guard AXIsProcessTrusted() else {
            log("\(harness.rawValue) jump: skipped (axTrusted=false)")
            return
        }
        navQueue.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self = self else { return }
            let delays: [TimeInterval] = [0.0, 0.22]
            for (attempt, wait) in delays.enumerated() {
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                if self.attemptGPTJump(harness: harness, sessionId: sessionId, title: title, attempt: attempt) {
                    return
                }
            }
            self.log("\(harness.rawValue) jump FAILED id=\(sessionId) title=\"\(title)\"")
        }
    }

    private func attemptGPTJump(harness: HarnessKind, sessionId: String, title: String, attempt: Int) -> Bool {
        guard let app = harness.findRunningMainApp() else { return false }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var winsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef)
        guard status == .success, let wins = winsRef as? [AXUIElement], !wins.isEmpty else {
            log("\(harness.rawValue) attempt=\(attempt): AXWindows err=\(status.rawValue) axTrusted=\(AXIsProcessTrusted())")
            return status == .apiDisabled
        }

        let idPrefix = sessionId.count >= 8 ? String(sessionId.prefix(8)) : ""

        // Strict window-title check (never short-circuits on "Claude" / "ChatGPT" or generic fallback titles!)
        for w in wins {
            if !title.isEmpty, let wt = axString(w, kAXTitleAttribute),
               matchesWindowTitle(windowTitle: wt, target: title, for: harness) {
                AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                log("\(harness.rawValue) attempt=\(attempt): already on session window title=\"\(wt)\"")
                return true
            }
        }

        for mainWin in wins {
            let winOrigin = axPoint(mainWin)
            var queue: [(AXUIElement, Int)] = [(mainWin, 0)]
            var head = 0
            while head < queue.count && head < 2800 {
                let (el, depth) = queue[head]; head += 1
                let pos = axPoint(el)
                if depth > 6 && pos != .zero && pos.x > winOrigin.x + 500 { continue }

                let role = axString(el, kAXRoleAttribute) ?? ""
                if role == "AXLink" || role == "AXRow" || role == "AXOutlineRow" || role == "AXButton" || role == "AXCell" {
                    let urlStr = axURLString(el) ?? ""
                    let matchedByURL = !sessionId.isEmpty && (
                        urlStr.contains(sessionId)
                        || (!idPrefix.isEmpty && (urlStr.contains("/c/\(idPrefix)") || urlStr.contains("/chat/\(idPrefix)")))
                    )
                    let txt = combinedText(el)
                    let matchedByTitle = !title.isEmpty && matchesSessionTitle(candidate: txt, target: title, for: harness)
                    if matchedByURL || matchedByTitle {
                        AXUIElementPerformAction(mainWin, kAXRaiseAction as CFString)
                        if performPress(el) {
                            log("\(harness.rawValue) attempt=\(attempt): pressed \(role) url=\"\(urlStr.truncated(60))\" txt=\"\(txt.truncated(40))\"")
                            return true
                        }
                    }
                }
                if depth < 28, let children = axChildren(el) {
                    for c in children { queue.append((c, depth + 1)) }
                }
            }
        }
        return false
    }

    // MARK: - Title Matching & Generic/App Name Guards

    func isGenericOrAppTitle(_ s: String, for harness: HarnessKind? = nil) -> Bool {
        let norm = normalizeTitleForMatch(s)
        guard !norm.isEmpty else { return true }
        if Self.genericExactTitles.contains(norm) {
            return true
        }
        let kindsToCheck: [HarnessKind] = harness.map { [$0] } ?? HarnessKind.allCases
        for kind in kindsToCheck {
            let dn = normalizeTitleForMatch(kind.displayName)
            let sn = normalizeTitleForMatch(kind.shortName)
            if norm == dn || norm == sn || norm == "\(dn) 会话" || norm == "\(sn) 会话" || norm == "\(dn) 对话" || norm == "\(sn) 对话" {
                return true
            }
            for appName in kind.appBundleNames {
                let an = normalizeTitleForMatch(appName)
                if norm == an || norm == "\(an) 会话" || norm == "\(an) 对话" {
                    return true
                }
            }
        }
        return false
    }

    /// Strict window-level `AXTitle` check: NEVER short-circuits when `target` is generic/placeholder OR `windowTitle` is just an app name.
    func matchesWindowTitle(windowTitle: String, target: String, for harness: HarnessKind? = nil) -> Bool {
        let cleanWindowTitle = normalizeTitleForMatch(windowTitle)
        let cleanTarget = normalizeTitleForMatch(target)
        guard cleanTarget.count >= 4,
              !cleanWindowTitle.isEmpty,
              !isGenericOrAppTitle(cleanTarget, for: harness),
              !isGenericOrAppTitle(cleanWindowTitle, for: harness) else {
            return false
        }
        if cleanWindowTitle.contains(cleanTarget) {
            return true
        }
        if cleanTarget.count >= 10 {
            let prefixLen = min(14, cleanTarget.count)
            let targetPrefix = String(cleanTarget.prefix(prefixLen))
            if !isGenericOrAppTitle(targetPrefix, for: harness) && cleanWindowTitle.hasPrefix(targetPrefix) {
                return true
            }
        }
        if cleanWindowTitle.count >= 10 && cleanTarget.hasPrefix(cleanWindowTitle) {
            return true
        }
        return false
    }

    /// Sidebar element title matching without false-positive short-circuits on app names, generic placeholders, or short 1-3 char toolbar buttons (`"+"`, `"1"`, `"Chat"`, `"Code"`, `"Agent"`, `"新"`).
    func matchesSessionTitle(candidate: String, target: String, for harness: HarnessKind? = nil) -> Bool {
        let cleanCandidate = normalizeTitleForMatch(candidate)
        let cleanTarget = normalizeTitleForMatch(target)
        guard !cleanCandidate.isEmpty,
              !cleanTarget.isEmpty,
              !isGenericOrAppTitle(cleanTarget, for: harness),
              !isGenericOrAppTitle(cleanCandidate, for: harness) else {
            return false
        }

        // Forward match: sidebar row contains full target title (including optional trailing timestamp/badge text)
        if cleanTarget.count >= 2 && cleanCandidate.contains(cleanTarget) {
            return true
        }

        // Reverse / truncated match: sidebar row is a truncated prefix/substring of target
        if cleanTarget.contains(cleanCandidate) {
            if cleanCandidate.count >= 8 {
                return true
            }
            if cjkScalarCount(cleanCandidate) >= 4 && cleanTarget.hasPrefix(cleanCandidate) {
                return true
            }
        }

        // Ellipsis-stem match: when combinedText appends timestamp after ellipsis (e.g. "Move Session To Current… 2m")
        if let stem = extractEllipsisStem(from: candidate),
           !isGenericOrAppTitle(stem, for: harness),
           (stem.count >= 8 || cjkScalarCount(stem) >= 4),
           cleanTarget.hasPrefix(stem) {
            return true
        }

        return false
    }

    private func normalizeTitleForMatch(_ raw: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: "…", with: " ")
            .replacingOccurrences(of: "...", with: " ")
            .lowercased()
        let components = stripped.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        return components.joined(separator: " ")
    }

    private func extractEllipsisStem(from raw: String) -> String? {
        if let r = raw.range(of: "…") {
            let s = normalizeTitleForMatch(String(raw[..<r.lowerBound]))
            return s.isEmpty ? nil : s
        }
        if let r = raw.range(of: "...") {
            let s = normalizeTitleForMatch(String(raw[..<r.lowerBound]))
            return s.isEmpty ? nil : s
        }
        return nil
    }

    private func cjkScalarCount(_ s: String) -> Int {
        var count = 0
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x20000...0x2A6DF).contains(v)
                || (0xF900...0xFAFF).contains(v) {
                count += 1
            }
        }
        return count
    }

    // MARK: - AX Helpers

    private func findButton(in root: AXUIElement, matching label: String) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var head = 0
        while head < queue.count && head < 400 {
            let el = queue[head]; head += 1
            if (axString(el, kAXRoleAttribute) ?? "") == "AXButton" {
                let txt = combinedText(el)
                if txt.localizedCaseInsensitiveContains(label) { return el }
            }
            if let ch = axChildren(el) { queue.append(contentsOf: ch) }
        }
        return nil
    }

    private func performPress(_ el: AXUIElement, depth: Int = 0) -> Bool {
        _ = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)

        // For AXRow / AXOutlineRow in native AppKit or ARIA trees, setting AXSelected triggers row selection
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(el, kAXSelectedAttribute as CFString, &settable) == .success && settable.boolValue {
            if AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                _ = AXUIElementPerformAction(el, kAXPressAction as CFString)
                return true
            }
        }

        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
            return true
        }

        // Recursively try pressable descendants up to depth 3 (Electron AXRow -> AXCell -> AXGroup -> AXButton)
        if depth < 3, let ch = axChildren(el) {
            for c in ch.prefix(8) {
                if performPress(c, depth: depth + 1) {
                    return true
                }
            }
        }
        return false
    }

    private func combinedText(_ el: AXUIElement, depth: Int = 0) -> String {
        var parts: [String] = []
        for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            if let s = axString(el, attr)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                parts.append(s)
            }
        }
        if depth < 4, let ch = axChildren(el) {
            for c in ch.prefix(10) {
                let sub = combinedText(c, depth: depth + 1)
                if !sub.isEmpty {
                    parts.append(sub)
                }
            }
        }
        return parts.joined(separator: " ")
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func axURLString(_ el: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXURLAttribute as CFString, &ref) == .success else { return nil }
        if let url = ref as? URL { return url.absoluteString }
        return ref as? String
    }

    private func axPoint(_ el: AXUIElement) -> CGPoint {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &ref) == .success,
              let val = ref, CFGetTypeID(val) == AXValueGetTypeID() else { return .zero }
        var pt = CGPoint.zero
        AXValueGetValue(val as! AXValue, .cgPoint, &pt)
        return pt
    }

    private func axSize(_ el: AXUIElement) -> CGSize {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &ref) == .success,
              let val = ref, CFGetTypeID(val) == AXValueGetTypeID() else { return .zero }
        var sz = CGSize.zero
        AXValueGetValue(val as! AXValue, .cgSize, &sz)
        return sz
    }

    private func axChildren(_ el: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success else { return nil }
        return ref as? [AXUIElement]
    }

    private func cleanSessionId(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s == "default" || s.hasPrefix("sim-") || s == "startup-ready" { return "" }
        return s
    }

    private func urlEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?/")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func log(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }

        logLock.lock()
        defer { logLock.unlock() }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
           let sz = attrs[.size] as? UInt64, sz > 64 * 1024 {
            try? "".write(to: logURL, atomically: true, encoding: .utf8)
        }
        if FileManager.default.fileExists(atPath: logURL.path),
           let fh = try? FileHandle(forWritingTo: logURL) {
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
            try? fh.close()
        } else {
            try? data.write(to: logURL)
        }
    }
}
