import AppKit
import Foundation
import SQLite3

/// Monitors GPT / Codex (ChatGPT.app + Codex CLI/Desktop, BOTH local & cloud/durable/Work modes) via:
/// 1) Incremental tailing of ~/Library/Logs/com.openai.codex/YYYY/MM/DD/codex-desktop-*.log
///    ([desktop-notifications] received turn-complete / show notification kind=turn-complete|question|approval)
/// 2) ~/.codex/sqlite/codex.db (`local_thread_catalog` for titles & prefix matching + `active_chat_turns` for live ChatGPT streaming turns)
/// 3) Incremental byte-offset tailing of ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl (local Codex CLI/Desktop tool progress)
/// 4) ~/.codex/state_5.sqlite (legacy title fallback) & ~/.codex/logs_2.sqlite (local app-server approvals/input)
final class CodexMonitor {
    private struct FileOffset {
        var reader: LineBufferedTailReader
        var threadId: String
        var mutedHeartbeatTurnId: String?
        var pendingInputTargets: [String: String] = [:]
        var pendingInputFallbackTarget: String?
    }

    private struct ChatGPTThreadMeta {
        let prefixEpoch: UInt32
        let threadId: String
        let title: String
    }

    private struct ActiveChatTurnTrack {
        let observedMs: Int64
        var emittedSessionId: String
    }

    private struct CloudTurnTrack {
        var startedAt: Date
        var lastProgressAt: Date
        var turnId: String
        var stepCount: Int
    }

    private let queue = DispatchQueue(label: "com.agy.harnesspet.codex")
    private let codexHome: URL
    private let sessionsDir: URL
    private let desktopLogsDir: URL
    private let codexDBPath: String
    private let stateDBPath: String
    private let logsDBPath: String
    private var timer: DispatchSourceTimer?
    private var fileOffsets: [String: FileOffset] = [:]
    private var desktopLogReaders: [String: LineBufferedTailReader] = [:]
    private var cachedRollouts: [URL] = []
    private var cachedDesktopLogs: [URL] = []
    private var lastDirScanAt: Date = .distantPast
    private var threadTitles: [String: String] = [:]
    private var threadAsyncStatuses: [String: Int] = [:]
    private var codexCatalogIds: Set<String> = []
    private var chatgptCatalogIds: Set<String> = []
    private var chatgptThreads: [ChatGPTThreadMeta] = []
    private var durableToChatGPT: [String: String] = [:]
    private var durableCloudThreads: Set<String> = []
    private var explicitDurableCloudThreads: Set<String> = []
    private var subagentParentMap: [String: String] = [:]
    private var activeCloudTurns: [String: CloudTurnTrack] = [:]
    private var activeChatTurns: [String: ActiveChatTurnTrack] = [:]
    private var currentLoadedConvId: String = ""
    private var localWorkRouteActive: Bool = false
    private var localWorkRoutePreparedAt: Date = .distantPast
    private var activeWorkSessionId: String = ""
    private var workRouteGeneration: UInt64 = 0
    private var recentCompletedAt: [String: Date] = [:]
    private var recentPromptAt: [String: Date] = [:]
    private var lastLogRowId: Int64 = -1
    private var initialized = false

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let envHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
        self.codexHome = envHome.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex", isDirectory: true)
        self.sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        self.desktopLogsDir = home.appendingPathComponent("Library/Logs/com.openai.codex", isDirectory: true)
        self.codexDBPath = codexHome.appendingPathComponent("sqlite/codex.db").path
        self.stateDBPath = codexHome.appendingPathComponent("state_5.sqlite").path
        self.logsDBPath = codexHome.appendingPathComponent("logs_2.sqlite").path
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.7, repeating: 1.0, leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            self?.poll()
        }
        t.resume()
        self.timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func poll() {
        let asyncCompletions = refreshThreadCatalog(emitAsyncTransitions: initialized)
        let now = Date()
        if !initialized || now.timeIntervalSince(lastDirScanAt) >= 4.0 {
            cachedRollouts = findRecentRollouts(limit: 12)
            cachedDesktopLogs = findRecentDesktopLogs(limit: 10)
            lastDirScanAt = now
        }
        let recentRollouts = cachedRollouts
        let recentDesktopLogs = cachedDesktopLogs

        if !initialized {
            for f in recentRollouts {
                let tid = inferThreadId(from: f.lastPathComponent)
                seedSessionMetaParent(from: f, fallbackThreadId: tid)
                fileOffsets[f.path] = FileOffset(
                    reader: LineBufferedTailReader(url: f, startAtEnd: true),
                    threadId: tid
                )
            }
            for logURL in recentDesktopLogs {
                desktopLogReaders[logURL.path] = LineBufferedTailReader(url: logURL, startAtEnd: true)
            }
            seedActiveCloudTurns(from: recentDesktopLogs)
            if let initialTurns = queryActiveChatTurns() {
                var seeded: [String: ActiveChatTurnTrack] = [:]
                for (tid, ms) in initialTurns {
                    let resolved = resolveThreadInfo(rawId: tid)
                    seeded[tid] = ActiveChatTurnTrack(observedMs: ms, emittedSessionId: resolved.sessionId)
                }
                activeChatTurns = seeded
            }
            lastLogRowId = queryMaxLogRowId()
            initialized = true
            return
        }

        // 0) Unloaded background ChatGPT async turns that transitioned to status=3/4 in codex.db
        handleAsyncTransitions(asyncCompletions)

        // 1) Local Codex rollout JSONL tailing (1s stat/tail on cached recent files)
        for f in recentRollouts {
            var track = fileOffsets[f.path] ?? FileOffset(
                reader: LineBufferedTailReader(url: f, startAtEnd: false),
                threadId: inferThreadId(from: f.lastPathComponent)
            )
            let lines = track.reader.readNewLines(from: f)
            if !lines.isEmpty {
                processRolloutLines(lines, track: &track)
            }
            fileOffsets[f.path] = track
        }

        // 2) ChatGPT.app / Codex Desktop unified notification logs (covers durable/cloud/Work + local)
        for logURL in recentDesktopLogs {
            let reader = desktopLogReaders[logURL.path] ?? LineBufferedTailReader(url: logURL, startAtEnd: false)
            desktopLogReaders[logURL.path] = reader
            let lines = reader.readNewLines(from: logURL)
            if !lines.isEmpty {
                processDesktopLogLines(lines)
            }
        }

        // 3) ChatGPT.app live active_chat_turns table (covers standard cloud chats that don't emit durable turn-complete logs)
        pollActiveChatTurns()

        // 4) Reconcile active Codex cloud (`hostId=durable`) turns tracked from host-app-server-manager logs
        reconcileActiveCloudTurns()

        // 5) Local app-server SQLite logs (approval / request_user_input)
        pollLogsDatabase()
    }

    private func emit(
        phase: TaskPhase,
        sessionId: String,
        title: String = "",
        detail: String = "",
        eventId: String? = nil,
        projectId: String? = nil,
        isSubagent: Bool = false,
        isProgressUpdate: Bool = false,
        replacesSessionIds: [String] = [],
        silent: Bool = false
    ) {
        let effectiveProjectId = projectId ?? (isStandaloneDurableCloudThread(sessionId) ? "durable" : nil)
        PetStore.shared.ingest(
            harness: .gpt,
            hostHarness: .gpt,
            phase: phase,
            sessionId: sessionId,
            title: title,
            detail: detail,
            eventId: eventId,
            projectId: effectiveProjectId,
            isSubagent: isSubagent,
            isProgressUpdate: isProgressUpdate,
            replacesSessionIds: replacesSessionIds,
            silent: silent
        )
    }

    private func isStandaloneDurableCloudThread(_ sessionId: String) -> Bool {
        let trimmed = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Explicit `hostId=durable` metadata takes precedence even if the ID starts with `01`
        // or exists in `codexCatalogIds`; only defer to `/c/` when resolved to a ChatGPT web chat row.
        if explicitDurableCloudThreads.contains(trimmed) {
            return !chatgptCatalogIds.contains(trimmed)
        }
        guard !trimmed.hasPrefix("01") else { return false }
        return durableCloudThreads.contains(trimmed) && !codexCatalogIds.contains(trimmed)
    }

    static func rootAncestorThreadId(for threadId: String, parentMap: [String: String]) -> String {
        var current = threadId
        var visited: Set<String> = [current]
        while let parent = parentMap[current], !parent.isEmpty {
            if visited.contains(parent) {
                break // Cycle protection (e.g. A -> B -> A or self-edge)
            }
            visited.insert(parent)
            current = parent
        }
        return current
    }

    private func rootAncestorThreadId(for threadId: String) -> String {
        Self.rootAncestorThreadId(for: threadId, parentMap: subagentParentMap)
    }

    private func seedSessionMetaParent(from url: URL, fallbackThreadId: String) {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 8192), !data.isEmpty,
              let text = String(data: data, encoding: .utf8),
              let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first,
              let lineData = String(firstLine).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              (obj["type"] as? String) == "session_meta",
              let payload = obj["payload"] as? [String: Any] else { return }
        let tid = (payload["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackThreadId
        if let parentId = extractSubagentParentId(from: payload["source"]), !parentId.isEmpty, parentId != tid {
            subagentParentMap[tid] = parentId
        }
    }

    private func extractSubagentParentId(from sourceObj: Any?) -> String? {
        guard let src = sourceObj as? [String: Any],
              let sub = src["subagent"] as? [String: Any],
              let spawn = sub["thread_spawn"] as? [String: Any],
              let parentId = spawn["parent_thread_id"] as? String,
              !parentId.isEmpty else {
            return nil
        }
        return parentId
    }

    private func processRolloutLines(_ lines: [String], track: inout FileOffset) {
        var resolved = resolveThreadInfo(rawId: track.threadId)
        var isSubagentThread = subagentParentMap[track.threadId] != nil
        let muteHeartbeats = PetStore.shared.settings.muteCodexHeartbeats

        for rawLine in lines where !rawLine.isEmpty {
            guard let d = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            let type = (obj["type"] as? String) ?? ""
            let payload = (obj["payload"] as? [String: Any]) ?? [:]
            let pType = (payload["type"] as? String) ?? ""
            let ordinal = obj["ordinal"] as? Int ?? 0

            if type == "session_meta" {
                if let parentId = extractSubagentParentId(from: payload["source"]), parentId != track.threadId {
                    subagentParentMap[track.threadId] = parentId
                    isSubagentThread = true
                    resolved = resolveThreadInfo(rawId: track.threadId)
                }
                continue
            }

            if type == "event_msg" {
                switch pType {
                case "task_started":
                    let attr = payload["turn_attribution"] as? [String: Any]
                    let trigger = ((attr?["turn_trigger"] as? String) ?? "").lowercased()
                    let turnId = (attr?["turn_id"] as? String) ?? ""
                    if muteHeartbeats && (trigger.contains("automation") || trigger.contains("heartbeat")) {
                        track.mutedHeartbeatTurnId = turnId
                        continue
                    }
                    track.mutedHeartbeatTurnId = nil
                    track.pendingInputTargets.removeAll()
                    track.pendingInputFallbackTarget = nil
                    clearRecentCompleted(rawId: track.threadId, canonicalId: resolved.sessionId)
                    emit(
                        phase: .working,
                        sessionId: resolved.sessionId,
                        title: resolved.title,
                        detail: "GPT / Codex 开始执行任务…",
                        isSubagent: isSubagentThread
                    )

                case "task_complete":
                    let turnId = (payload["turn_id"] as? String) ?? ""
                    if let muted = track.mutedHeartbeatTurnId, !muted.isEmpty && muted == turnId {
                        track.mutedHeartbeatTurnId = nil
                        continue
                    }
                    track.pendingInputTargets.removeAll()
                    track.pendingInputFallbackTarget = nil
                    let err = payload["error"]
                    if err != nil && !(err is NSNull) {
                        emit(
                            phase: .error,
                            sessionId: resolved.sessionId,
                            title: resolved.title,
                            detail: "任务执行出错，请回 Codex 查看",
                            eventId: "codex-err-\(track.threadId)-\(ordinal)",
                            isSubagent: isSubagentThread
                        )
                    } else {
                        let lastMsg = (payload["last_agent_message"] as? String) ?? ""
                        let detail = lastMsg.isEmpty ? "本轮任务已完成，点击切回 GPT / Codex" : lastMsg.truncated(75)
                        let eventId = "codex-done-\(track.threadId)-\(turnId.isEmpty ? String(ordinal) : turnId)"
                        markCompleted(rawId: track.threadId, canonicalId: resolved.sessionId)
                        emit(
                            phase: .completed,
                            sessionId: resolved.sessionId,
                            title: resolved.title,
                            detail: detail,
                            eventId: eventId,
                            isSubagent: isSubagentThread
                        )
                    }

                case "turn_aborted":
                    track.pendingInputTargets.removeAll()
                    track.pendingInputFallbackTarget = nil
                    emit(
                        phase: .idle,
                        sessionId: resolved.sessionId,
                        title: resolved.title,
                        detail: "",
                        isSubagent: isSubagentThread
                    )

                case "error":
                    emit(
                        phase: .error,
                        sessionId: resolved.sessionId,
                        title: resolved.title,
                        detail: (payload["message"] as? String)?.truncated(75) ?? "Codex 执行报错",
                        eventId: "codex-errm-\(track.threadId)-\(ordinal)",
                        isSubagent: isSubagentThread
                    )

                default:
                    break
                }
            } else if type == "response_item" {
                if pType == "function_call" || pType == "custom_tool_call" {
                    let name = (payload["name"] as? String) ?? ""
                    let callId = (payload["call_id"] as? String) ?? (payload["id"] as? String) ?? "\(ordinal)"
                    if name == "request_user_input" || name == "request_user_input_async" || name == "ask_user_question" {
                        let qDetail = extractCodexQuestion(payload["arguments"] ?? payload["input"])
                        let rootId = rootAncestorThreadId(for: track.threadId)
                        let promptTarget = resolveThreadInfo(rawId: rootId)
                        track.pendingInputTargets[callId] = promptTarget.sessionId
                        track.pendingInputFallbackTarget = promptTarget.sessionId
                        markPrompted(rawId: track.threadId, canonicalId: promptTarget.sessionId)
                        emit(
                            phase: .needsInput,
                            sessionId: promptTarget.sessionId,
                            title: promptTarget.title,
                            detail: qDetail.isEmpty ? "GPT / Codex 正在等待你的输入" : "提问：\(qDetail)",
                            eventId: "codex-ask-\(callId)",
                            isSubagent: false
                        )
                    } else if !name.isEmpty && track.mutedHeartbeatTurnId == nil {
                        emit(
                            phase: .working,
                            sessionId: resolved.sessionId,
                            title: resolved.title,
                            detail: "正在执行工具: \(name)",
                            isSubagent: isSubagentThread,
                            isProgressUpdate: true,
                            replacesSessionIds: [track.threadId]
                        )
                    }
                } else if pType == "function_call_output" || pType == "custom_tool_call_output" {
                    let callId = (payload["call_id"] as? String) ?? ""
                    let targetSessionId: String?
                    if !callId.isEmpty, let mapped = track.pendingInputTargets.removeValue(forKey: callId) {
                        targetSessionId = mapped
                        if track.pendingInputTargets.isEmpty {
                            track.pendingInputFallbackTarget = nil
                        }
                    } else if callId.isEmpty, let fallback = track.pendingInputFallbackTarget {
                        targetSessionId = fallback
                        track.pendingInputTargets.removeAll()
                        track.pendingInputFallbackTarget = nil
                    } else {
                        targetSessionId = nil
                    }
                    if let targetId = targetSessionId {
                        let targetResolved = resolveThreadInfo(rawId: targetId)
                        let targetIsSubagent = (targetId == resolved.sessionId) ? isSubagentThread : false
                        emit(
                            phase: .working,
                            sessionId: targetResolved.sessionId,
                            title: targetResolved.title,
                            detail: "已收到输入，继续执行中…",
                            isSubagent: targetIsSubagent
                        )
                    }
                }
            }
        }
    }

    // MARK: - Unified ChatGPT.app / Codex Desktop Log Tailing

    private func processDesktopLogLines(_ lines: [String]) {
        for line in lines where !line.isEmpty {
            // A) Track active ChatGPT route & Work turn start/cancel (`IAB_LIFECYCLE`)
            if line.contains("IAB_LIFECYCLE") {
                if line.contains("ownerRoutePath=") {
                    let rawRoute = extractKV(from: line, key: "ownerRoutePath")
                    let decodedRoute = rawRoute.removingPercentEncoding ?? rawRoute
                    if decodedRoute.hasPrefix("/local/") {
                        var cloudPart = String(decodedRoute.dropFirst(7))
                        let isDurableRoute = cloudPart.contains("hostId=durable")
                        if let cut = cloudPart.firstIndex(where: { $0 == "?" || $0 == "#" || $0 == "/" }) {
                            cloudPart = String(cloudPart[..<cut])
                        }
                        if isDurableRoute && isTrackableCloudThreadId(cloudPart) {
                            rememberDurableCloudThread(cloudPart, explicit: true)
                        }
                        currentLoadedConvId = ""
                    } else if decodedRoute.hasPrefix("/c/") {
                        var convPart = String(decodedRoute.dropFirst(3))
                        if let cut = convPart.firstIndex(where: { $0 == "?" || $0 == "#" || $0 == "/" }) {
                            convPart = String(convPart[..<cut])
                        }
                        if !convPart.isEmpty && !convPart.hasPrefix("local-chatgpt:") && !convPart.hasPrefix("client-new-thread:") {
                            currentLoadedConvId = convPart
                            let isFreshUnboundWorkRoute = localWorkRouteActive
                                && (activeWorkSessionId.isEmpty || activeWorkSessionId == "gpt-work-active")
                                && Date().timeIntervalSince(localWorkRoutePreparedAt) <= 30.0
                            if isFreshUnboundWorkRoute {
                                handleAsyncTransitions(refreshThreadCatalog(emitAsyncTransitions: true))
                                let prevWorkSid = activeWorkSessionId
                                let resolved = resolveThreadInfo(rawId: convPart)
                                activeWorkSessionId = resolved.sessionId
                                clearRecentCompleted(rawId: convPart, canonicalId: resolved.sessionId)
                                var aliases = ["gpt-work-active", convPart]
                                if !prevWorkSid.isEmpty { aliases.append(prevWorkSid) }
                                emit(
                                    phase: .working,
                                    sessionId: resolved.sessionId,
                                    title: resolved.title,
                                    detail: "GPT 正在思考与回复中…",
                                    replacesSessionIds: aliases
                                )
                            } else if localWorkRouteActive
                                && (activeWorkSessionId.isEmpty || activeWorkSessionId == "gpt-work-active")
                                && Date().timeIntervalSince(localWorkRoutePreparedAt) > 30.0 {
                                localWorkRouteActive = false
                                localWorkRoutePreparedAt = .distantPast
                                activeWorkSessionId = ""
                            }
                        } else {
                            // `local-chatgpt:*` or `client-new-thread:*` transient pre-assignment route
                            currentLoadedConvId = ""
                        }
                    } else if !decodedRoute.isEmpty {
                        // Navigated away from `/c/<id>` (e.g. `ownerRoutePath=/` New Chat or `/settings/...`):
                        // clear `currentLoadedConvId` so a subsequent new chat never re-marks the previous conversation `.working`!
                        currentLoadedConvId = ""
                    }
                } else if line.contains("prepared local Work session route") {
                    localWorkRouteActive = true
                    localWorkRoutePreparedAt = Date()
                    workRouteGeneration &+= 1
                    if !currentLoadedConvId.isEmpty {
                        let prevWorkSid = activeWorkSessionId
                        let resolved = resolveThreadInfo(rawId: currentLoadedConvId)
                        activeWorkSessionId = resolved.sessionId
                        clearRecentCompleted(rawId: currentLoadedConvId, canonicalId: resolved.sessionId)
                        var aliases = ["gpt-work-active", currentLoadedConvId]
                        if !prevWorkSid.isEmpty && prevWorkSid != resolved.sessionId {
                            if prevWorkSid == "gpt-work-active" { aliases.append(prevWorkSid) }
                        }
                        emit(
                            phase: .working,
                            sessionId: resolved.sessionId,
                            title: resolved.title,
                            detail: "GPT 正在思考与回复中…",
                            replacesSessionIds: aliases
                        )
                    } else {
                        activeWorkSessionId = "gpt-work-active"
                        emit(
                            phase: .working,
                            sessionId: "gpt-work-active",
                            title: "GPT / ChatGPT",
                            detail: "GPT 正在思考与回复中…"
                        )
                    }
                } else if line.contains("canceled local Work session route") {
                    localWorkRouteActive = false
                    localWorkRoutePreparedAt = .distantPast
                    let endedWorkSid = activeWorkSessionId
                    let endedGen = workRouteGeneration
                    activeWorkSessionId = ""
                    emit(phase: .idle, sessionId: "gpt-work-active", silent: true)

                    // Safety-net relaxation when a Work route is cancelled/aborted by the user (or finishes without a
                    // matching `turn-complete` ID): wait 1.2s for any trailing `turn-complete` / `refetch_completed`,
                    // then clear any stranded `.working` state on `endedWorkSid`.
                    if !endedWorkSid.isEmpty && endedWorkSid != "gpt-work-active" {
                        queue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                            guard let self = self else { return }
                            guard !self.localWorkRouteActive, self.workRouteGeneration == endedGen else { return }
                            guard !self.wasRecentlyCompleted(rawId: endedWorkSid, canonicalId: endedWorkSid, within: 15.0) else { return }
                            let stillStreaming = self.activeChatTurns.contains {
                                $0.key == endedWorkSid || $0.value.emittedSessionId == endedWorkSid
                            }
                            guard !stillStreaming else { return }
                            DispatchQueue.main.async {
                                let stuckWorking = PetStore.shared.sessions.values.contains {
                                    $0.hostHarness == .gpt && $0.sessionId == endedWorkSid && $0.phase == .working
                                }
                                if stuckWorking {
                                    PetStore.shared.ingest(
                                        harness: .gpt,
                                        hostHarness: .gpt,
                                        phase: .idle,
                                        sessionId: endedWorkSid,
                                        silent: true
                                    )
                                }
                            }
                        }
                    }
                }
                continue
            }

            // B) Primary ChatGPT / ChatGPT Work (`tpp`) turn state & completion signal!
            if line.contains("chatgpt_conversation_refetch_completed") {
                let reason = extractKV(from: line, key: "reason")
                let convId = extractKV(from: line, key: "conversationId")
                let statusAfter = extractKV(from: line, key: "statusAfter")
                let mappingSize = extractKV(from: line, key: "mappingSize")
                let snapshotMappingSize = extractKV(from: line, key: "snapshotMappingSize")
                guard !convId.isEmpty else { continue }

                if statusAfter == "active-tpp-turn" || statusAfter == "streaming" {
                    handleAsyncTransitions(refreshThreadCatalog(emitAsyncTransitions: true))
                    let resolved = resolveThreadInfo(rawId: convId)
                    clearRecentCompleted(rawId: convId, canonicalId: resolved.sessionId)
                    emit(
                        phase: .working,
                        sessionId: resolved.sessionId,
                        title: resolved.title,
                        detail: "GPT 正在思考与执行中…",
                        replacesSessionIds: ["gpt-work-active", convId]
                    )
                } else if reason == "explicit_update" {
                    handleAsyncTransitions(refreshThreadCatalog(emitAsyncTransitions: true))
                    let resolved = resolveThreadInfo(rawId: convId)
                    var aliases = ["gpt-work-active", convId]
                    if !activeWorkSessionId.isEmpty && (activeWorkSessionId == resolved.sessionId || activeWorkSessionId == convId || activeWorkSessionId == "gpt-work-active") {
                        aliases.append(activeWorkSessionId)
                    }
                    // ChatGPT.app omits `canceled local Work session route` on fast single-turn replies,
                    // so always release the local Work route state when explicit_update reports idle/error.
                    if statusAfter == "error" || statusAfter == "idle" || statusAfter.isEmpty {
                        resetLocalWorkRouteIfMatching(rawId: convId, canonicalId: resolved.sessionId)
                    }

                    if statusAfter == "error" {
                        let ts = Int(Date().timeIntervalSince1970)
                        emit(
                            phase: .error,
                            sessionId: resolved.sessionId,
                            title: resolved.title,
                            detail: "GPT 回复执行出错，请切回查看",
                            eventId: "codex-refetch-err-\(convId)-\(mappingSize)-\(ts)",
                            replacesSessionIds: aliases
                        )
                    } else if statusAfter == "idle" || statusAfter.isEmpty {
                        for (durId, chatId) in durableToChatGPT where chatId == resolved.sessionId || chatId == convId {
                            aliases.append(durId)
                        }
                        if !wasRecentlyCompleted(rawId: convId, canonicalId: resolved.sessionId, within: 12.0) {
                            markCompleted(rawId: convId, canonicalId: resolved.sessionId)
                            let ts = Int(Date().timeIntervalSince1970)
                            emit(
                                phase: .completed,
                                sessionId: resolved.sessionId,
                                title: resolved.title,
                                detail: "本轮回复已完成，点击切回 GPT",
                                eventId: "codex-refetch-done-\(convId)-\(mappingSize)-\(ts)",
                                replacesSessionIds: aliases
                            )
                        } else {
                            // Reconcile any remaining durable/placeholder `.working` alias silently without double chime
                            emit(
                                phase: .completed,
                                sessionId: resolved.sessionId,
                                title: resolved.title,
                                detail: "本轮回复已完成，点击切回 GPT",
                                replacesSessionIds: aliases,
                                silent: true
                            )
                        }
                    }
                } else if statusAfter == "idle" || statusAfter == "error" {
                    // Background pubsub reconnect (`reason=missed_messages` etc.): if this conversation was tracked
                    // as `.working` and has now settled to `idle`/`error`, reconcile it so it never stays stuck!
                    guard !(localWorkRouteActive && (activeWorkSessionId == convId || currentLoadedConvId == convId)) else {
                        continue
                    }
                    handleAsyncTransitions(refreshThreadCatalog(emitAsyncTransitions: true))
                    let resolved = resolveThreadInfo(rawId: convId)
                    let grewMessages = !mappingSize.isEmpty && !snapshotMappingSize.isEmpty && mappingSize != snapshotMappingSize
                    let recentlyDone = wasRecentlyCompleted(rawId: convId, canonicalId: resolved.sessionId, within: 12.0)
                    DispatchQueue.main.async { [weak self] in
                        let isStuckWorking = PetStore.shared.sessions.values.contains {
                            $0.hostHarness == .gpt
                                && ($0.sessionId == resolved.sessionId || $0.sessionId == convId)
                                && $0.phase == .working
                        }
                        guard isStuckWorking else { return }
                        if statusAfter == "error" {
                            let ts = Int(Date().timeIntervalSince1970)
                            self?.emit(
                                phase: .error,
                                sessionId: resolved.sessionId,
                                title: resolved.title,
                                detail: "GPT 回复执行出错，请切回查看",
                                eventId: "codex-refetch-err-\(convId)-\(mappingSize)-\(ts)",
                                replacesSessionIds: ["gpt-work-active", convId]
                            )
                        } else if grewMessages && !recentlyDone {
                            self?.queue.async {
                                guard let self = self else { return }
                                guard !self.wasRecentlyCompleted(rawId: convId, canonicalId: resolved.sessionId, within: 12.0) else { return }
                                self.markCompleted(rawId: convId, canonicalId: resolved.sessionId)
                                let ts = Int(Date().timeIntervalSince1970)
                                self.emit(
                                    phase: .completed,
                                    sessionId: resolved.sessionId,
                                    title: resolved.title,
                                    detail: "本轮回复已完成，点击切回 GPT",
                                    eventId: "codex-refetch-reconcile-\(convId)-\(mappingSize)-\(ts)",
                                    replacesSessionIds: ["gpt-work-active", convId]
                                )
                            }
                        } else {
                            self?.emit(
                                phase: .idle,
                                sessionId: resolved.sessionId,
                                replacesSessionIds: ["gpt-work-active", convId],
                                silent: true
                            )
                        }
                    }
                }
                continue
            }

            // B2) Codex Cloud (`hostId=durable`) & host-app-server-manager live turn signals
            //     (remote VM tasks have no local `rollout-*.jsonl` and are not written to `codex.db`)
            if line.contains("[host-app-server-manager]") {
                processHostAppServerLine(line)
                continue
            }

            // Refresh heartbeat timestamp for already-active Codex cloud turns when AppServerConnection polls them
            if line.contains("[AppServerConnection]"),
               (line.contains("method=thread/items/list") || line.contains("method=thread/read") || line.contains("method=mcpServerStatus/list")) {
                let convId = extractKV(from: line, key: "conversationId")
                if !convId.isEmpty, var track = activeCloudTurns[convId] {
                    track.lastProgressAt = Date()
                    activeCloudTurns[convId] = track
                }
                continue
            }

            // C) Codex durable / local agent `[desktop-notifications]` (`turn-complete`, `question`, `approval`)
            guard line.contains("[desktop-notifications]") else { continue }
            if line.contains("service starting") || line.contains("ResizeObserver") { continue }

            if line.contains("received turn-complete") {
                let rawConvId = extractKV(from: line, key: "conversationId")
                let turnId = extractKV(from: line, key: "turnId")
                guard !rawConvId.isEmpty else { continue }
                emitDesktopCompletion(rawConvId: rawConvId, turnId: turnId)
            } else if line.contains("show notification") || line.contains("forward show") {
                let kind = extractKV(from: line, key: "kind").lowercased()
                guard !kind.isEmpty else { continue }

                var rawConvId = extractKV(from: line, key: "conversationId")
                var tokenId = extractKV(from: line, key: "requestId")
                if tokenId == "undefined" || tokenId == "null" { tokenId = "" }

                let notifParts = extractNotificationIdParts(from: line)
                if notifParts.count >= 3 && notifParts[2] == "durable" {
                    let durId = rawConvId.isEmpty && notifParts.count >= 4 ? notifParts[3] : rawConvId
                    if isTrackableCloudThreadId(durId) {
                        rememberDurableCloudThread(durId, explicit: true)
                    }
                }
                if rawConvId.isEmpty, notifParts.count >= 4 {
                    rawConvId = notifParts[3]
                }
                if tokenId.isEmpty, notifParts.count >= 5 {
                    tokenId = notifParts[4]
                }
                guard !rawConvId.isEmpty else { continue }

                if kind == "turn-complete" || kind == "turn_complete" || kind == "task-complete" {
                    emitDesktopCompletion(rawConvId: rawConvId, turnId: tokenId)
                } else if kind.contains("approv") || kind.contains("permission") {
                    emitDesktopPrompt(rawConvId: rawConvId, phase: .needsApproval, tokenId: tokenId, detail: "GPT / Codex 请求你的执行授权")
                } else if kind == "question" || kind.contains("input") || kind.contains("elicitation") {
                    emitDesktopPrompt(rawConvId: rawConvId, phase: .needsInput, tokenId: tokenId, detail: "GPT / Codex 正在等待你的输入或回答")
                } else if kind.contains("error") || kind.contains("fail") {
                    let resolved = resolveThreadInfo(rawId: rawConvId, allowActiveWorkFallback: true)
                    clearActiveCloudTurn(rawId: rawConvId, canonicalId: resolved.sessionId)
                    var aliases = ["gpt-work-active", rawConvId]
                    if !activeWorkSessionId.isEmpty && (activeWorkSessionId == resolved.sessionId || activeWorkSessionId == "gpt-work-active") {
                        aliases.append(activeWorkSessionId)
                    }
                    resetLocalWorkRouteIfMatching(rawId: rawConvId, canonicalId: resolved.sessionId)
                    let eid = "codex-dlog-err-\(rawConvId)-\(tokenId.isEmpty ? String(Int(Date().timeIntervalSince1970)) : tokenId)"
                    emit(
                        phase: .error,
                        sessionId: resolved.sessionId,
                        title: resolved.title,
                        detail: "GPT / Codex 任务执行出错，请切回查看",
                        eventId: eid,
                        replacesSessionIds: aliases
                    )
                }
            }
        }
    }

    private func emitDesktopCompletion(rawConvId: String, turnId: String) {
        handleAsyncTransitions(refreshThreadCatalog(emitAsyncTransitions: true))
        let resolved = resolveThreadInfo(rawId: rawConvId, allowActiveWorkFallback: true)
        clearActiveCloudTurn(rawId: rawConvId, canonicalId: resolved.sessionId)
        var aliases = ["gpt-work-active", rawConvId]
        if !activeWorkSessionId.isEmpty && (activeWorkSessionId == resolved.sessionId || activeWorkSessionId == "gpt-work-active") {
            aliases.append(activeWorkSessionId)
        }
        resetLocalWorkRouteIfMatching(rawId: rawConvId, canonicalId: resolved.sessionId)

        if wasRecentlyCompleted(rawId: rawConvId, canonicalId: resolved.sessionId, within: 12.0) {
            // Even within the 12s dedup window (e.g. `show notification` arriving 4s after `received turn-complete`,
            // right after `codex.db` synced the canonical ChatGPT conversation ID & title!), silently collapse any
            // split `rawConvId` / `canonicalId` session keys so `canonicalId` is NEVER left stuck in `.working`!
            markCompleted(rawId: rawConvId, canonicalId: resolved.sessionId)
            if resolved.sessionId != rawConvId || !PetStore.isGenericSessionTitle(resolved.title) {
                emit(
                    phase: .completed,
                    sessionId: resolved.sessionId,
                    title: resolved.title,
                    detail: "本轮任务已完成，点击切回 GPT / Codex",
                    replacesSessionIds: aliases,
                    silent: true
                )
            }
            return
        }
        markCompleted(rawId: rawConvId, canonicalId: resolved.sessionId)
        let suffix = turnId.isEmpty ? String(Int(Date().timeIntervalSince1970)) : turnId
        let eventId = "codex-done-\(rawConvId)-\(suffix)"
        emit(
            phase: .completed,
            sessionId: resolved.sessionId,
            title: resolved.title,
            detail: "本轮任务已完成，点击切回 GPT / Codex",
            eventId: eventId,
            replacesSessionIds: aliases
        )
    }

    private func emitDesktopPrompt(rawConvId: String, phase: TaskPhase, tokenId: String, detail: String) {
        handleAsyncTransitions(refreshThreadCatalog(emitAsyncTransitions: true))
        let resolved = resolveThreadInfo(rawId: rawConvId, allowActiveWorkFallback: true)
        var aliases = ["gpt-work-active", rawConvId]
        if !activeWorkSessionId.isEmpty {
            if activeWorkSessionId == "gpt-work-active" {
                activeWorkSessionId = resolved.sessionId
            } else if activeWorkSessionId == resolved.sessionId {
                aliases.append(activeWorkSessionId)
            }
        }
        if wasRecentlyPrompted(rawId: rawConvId, canonicalId: resolved.sessionId, within: 6.0) {
            if resolved.sessionId != rawConvId {
                emit(
                    phase: phase,
                    sessionId: resolved.sessionId,
                    title: resolved.title,
                    detail: detail,
                    replacesSessionIds: aliases,
                    silent: true
                )
            }
            return
        }
        markPrompted(rawId: rawConvId, canonicalId: resolved.sessionId)
        let suffix = tokenId.isEmpty ? String(Int(Date().timeIntervalSince1970)) : tokenId
        let prefix = (phase == .needsApproval) ? "codex-dlog-appr" : "codex-dlog-ask"
        emit(
            phase: phase,
            sessionId: resolved.sessionId,
            title: resolved.title,
            detail: detail,
            eventId: "\(prefix)-\(rawConvId)-\(suffix)",
            replacesSessionIds: aliases
        )
    }

    // MARK: - Codex Cloud (`hostId=durable`) Host App-Server Log Tracking

    /// Reconstructs already-in-flight Codex cloud turns from the trailing window of today's
    /// desktop logs on startup, so restarting CuePet mid-task still displays active cloud status.
    private func seedActiveCloudTurns(from logURLs: [URL]) {
        guard HarnessKind.gpt.findRunningMainApp() != nil else { return }
        let now = Date()
        let lookbackCutoff = now.addingTimeInterval(-900.0)   // scan last 15 min
        let activeCutoff = now.addingTimeInterval(-600.0)     // keep if active in last 10 min

        let fracFormatter = ISO8601DateFormatter()
        fracFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plainFormatter = ISO8601DateFormatter()
        plainFormatter.formatOptions = [.withInternetDateTime]

        var datedLines: [(ts: Date, line: String)] = []
        let maxTailBytes: UInt64 = 512 * 1024

        for url in logURLs {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let fileSize = attrs[.size] as? UInt64, fileSize > 0,
                  let fh = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? fh.close() }
            let startOffset = fileSize > maxTailBytes ? (fileSize - maxTailBytes) : 0
            try? fh.seek(toOffset: startOffset)
            guard let data = try? fh.readToEnd(),
                  let text = String(data: data, encoding: .utf8) else { continue }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            let slice = startOffset > 0 ? lines.dropFirst() : lines[...]
            for sub in slice {
                let line = String(sub)
                guard line.contains("[host-app-server-manager]")
                        || line.contains("[desktop-notifications]")
                        || (line.contains("[AppServerConnection]") && (line.contains("method=thread/items/list") || line.contains("method=thread/read") || line.contains("method=mcpServerStatus/list"))) else {
                    continue
                }
                guard let ts = parseLogTimestamp(line, frac: fracFormatter, plain: plainFormatter),
                      ts >= lookbackCutoff else {
                    continue
                }
                datedLines.append((ts, line))
            }
        }

        datedLines.sort { $0.ts < $1.ts }
        var seeded: [String: CloudTurnTrack] = [:]

        for entry in datedLines {
            let line = entry.line
            let ts = entry.ts

            if line.contains("[host-app-server-manager]") {
                if line.contains("Conversation created") && line.contains("vmEvent=thread_created") {
                    let tid = extractKV(from: line, key: "threadId")
                    let cid = tid.isEmpty ? extractKV(from: line, key: "conversationId") : tid
                    guard isTrackableCloudThreadId(cid) else { continue }
                    rememberDurableCloudThread(cid)
                    seeded[cid] = CloudTurnTrack(startedAt: ts, lastProgressAt: ts, turnId: "", stepCount: 0)
                } else if line.contains("Reasoning summary turn-start config resolved") {
                    let cid = extractKV(from: line, key: "conversationId")
                    guard isTrackableCloudThreadId(cid), !cid.hasPrefix("01") else { continue }
                    rememberDurableCloudThread(cid)
                    let prev = seeded[cid]
                    seeded[cid] = CloudTurnTrack(
                        startedAt: prev?.startedAt ?? ts,
                        lastProgressAt: ts,
                        turnId: prev?.turnId ?? "",
                        stepCount: prev?.stepCount ?? 0
                    )
                } else if line.contains("Reasoning summary item completed") || line.contains("Reasoning summary part added") {
                    let tid = extractKV(from: line, key: "threadId")
                    guard isTrackableCloudThreadId(tid), !tid.hasPrefix("01") else { continue }
                    rememberDurableCloudThread(tid)
                    let turnId = extractKV(from: line, key: "turnId")
                    if var track = seeded[tid] {
                        if !turnId.isEmpty && !track.turnId.isEmpty && track.turnId != turnId {
                            track.turnId = turnId
                            track.stepCount = 1
                        } else {
                            if !turnId.isEmpty { track.turnId = turnId }
                            track.stepCount += 1
                        }
                        track.lastProgressAt = ts
                        seeded[tid] = track
                    } else {
                        seeded[tid] = CloudTurnTrack(startedAt: ts, lastProgressAt: ts, turnId: turnId, stepCount: 1)
                    }
                }
            } else if line.contains("[AppServerConnection]") {
                let convId = extractKV(from: line, key: "conversationId")
                if !convId.isEmpty, var track = seeded[convId], ts > track.lastProgressAt {
                    track.lastProgressAt = ts
                    seeded[convId] = track
                }
            } else if line.contains("[desktop-notifications]") {
                var rawConvId = extractKV(from: line, key: "conversationId")
                if rawConvId.isEmpty {
                    let parts = extractNotificationIdParts(from: line)
                    if parts.count >= 4 { rawConvId = parts[3] }
                }
                guard !rawConvId.isEmpty else { continue }
                let kind = extractKV(from: line, key: "kind").lowercased()
                let isEnd = line.contains("received turn-complete")
                    || kind == "turn-complete" || kind == "turn_complete" || kind == "task-complete"
                    || kind.contains("error") || kind.contains("fail")
                if isEnd {
                    seeded.removeValue(forKey: rawConvId)
                    let resolved = resolveThreadInfo(rawId: rawConvId)
                    seeded.removeValue(forKey: resolved.sessionId)
                }
            }
        }

        for (tid, track) in seeded where track.lastProgressAt >= activeCutoff {
            activeCloudTurns[tid] = track
            let resolved = resolveThreadInfo(rawId: tid)
            let detail = track.stepCount > 0
                ? "Codex 云端任务运行中（第 \(track.stepCount) 步）…"
                : "Codex 云端任务正在执行中…"
            emit(
                phase: .working,
                sessionId: resolved.sessionId,
                title: resolved.title,
                detail: detail,
                replacesSessionIds: tid == resolved.sessionId ? [] : [tid],
                silent: true
            )
        }
    }

    private func parseLogTimestamp(_ line: String, frac: ISO8601DateFormatter, plain: ISO8601DateFormatter) -> Date? {
        guard let sp = line.firstIndex(of: " ") else { return nil }
        let token = String(line[..<sp])
        return frac.date(from: token) ?? plain.date(from: token)
    }

    private func processHostAppServerLine(_ line: String) {
        let now = Date()

        // 1) New Codex cloud VM thread created
        if line.contains("Conversation created") && line.contains("vmEvent=thread_created") {
            let tid = extractKV(from: line, key: "threadId")
            let cid = tid.isEmpty ? extractKV(from: line, key: "conversationId") : tid
            guard isTrackableCloudThreadId(cid) else { return }
            rememberDurableCloudThread(cid, explicit: line.contains("hostId=durable"))
            let resolved = resolveThreadInfo(rawId: cid)
            clearRecentCompleted(rawId: cid, canonicalId: resolved.sessionId)
            activeCloudTurns[cid] = CloudTurnTrack(startedAt: now, lastProgressAt: now, turnId: "", stepCount: 0)
            if resolved.sessionId != cid {
                activeCloudTurns[resolved.sessionId] = activeCloudTurns[cid]
            }
            emit(
                phase: .working,
                sessionId: resolved.sessionId,
                title: resolved.title,
                detail: "Codex 云端任务已启动，正在执行中…",
                replacesSessionIds: cid == resolved.sessionId ? [] : [cid]
            )
            return
        }

        // 0) Explicit durable VM lifecycle connected event
        if line.contains("VM lifecycle") && line.contains("hostId=durable") {
            let tid = extractKV(from: line, key: "threadId")
            if isTrackableCloudThreadId(tid) {
                rememberDurableCloudThread(tid, explicit: true)
            }
        }

        // 2) Turn started (initial or follow-up turn inside cloud/local thread)
        if line.contains("Reasoning summary turn-start config resolved") {
            let cid = extractKV(from: line, key: "conversationId")
            guard isTrackableCloudThreadId(cid) else { return }
            let isCloud = !cid.hasPrefix("01")
            if isCloud { rememberDurableCloudThread(cid) }
            let resolved = resolveThreadInfo(rawId: cid)
            clearRecentCompleted(rawId: cid, canonicalId: resolved.sessionId)
            let existing = activeCloudTurns[cid]
            activeCloudTurns[cid] = CloudTurnTrack(
                startedAt: existing?.startedAt ?? now,
                lastProgressAt: now,
                turnId: existing?.turnId ?? "",
                stepCount: existing?.stepCount ?? 0
            )
            emit(
                phase: .working,
                sessionId: resolved.sessionId,
                title: resolved.title,
                detail: isCloud ? "Codex 云端任务正在思考与执行中…" : "GPT / Codex 开始执行任务…",
                replacesSessionIds: cid == resolved.sessionId ? [] : [cid]
            )
            return
        }

        // 3) Live streaming reasoning progress (also picks up already-running cloud tasks mid-turn!)
        if line.contains("Reasoning summary item completed") || line.contains("Reasoning summary part added") {
            let tid = extractKV(from: line, key: "threadId")
            guard isTrackableCloudThreadId(tid) else { return }
            let turnId = extractKV(from: line, key: "turnId")
            let isCloud = !tid.hasPrefix("01")
            if isCloud { rememberDurableCloudThread(tid) }
            let resolved = resolveThreadInfo(rawId: tid)
            guard !wasRecentlyCompleted(rawId: tid, canonicalId: resolved.sessionId, within: 12.0) else { return }

            if var track = activeCloudTurns[tid] {
                if !turnId.isEmpty && !track.turnId.isEmpty && track.turnId != turnId {
                    track.turnId = turnId
                    track.stepCount = 1
                } else {
                    if !turnId.isEmpty { track.turnId = turnId }
                    track.stepCount += 1
                }
                track.lastProgressAt = now
                activeCloudTurns[tid] = track
                emit(
                    phase: .working,
                    sessionId: resolved.sessionId,
                    title: resolved.title,
                    detail: isCloud ? "云端任务思考中（第 \(track.stepCount) 步）…" : "GPT / Codex 思考中（第 \(track.stepCount) 步）…",
                    isProgressUpdate: true,
                    replacesSessionIds: tid == resolved.sessionId ? [] : [tid]
                )
            } else {
                activeCloudTurns[tid] = CloudTurnTrack(startedAt: now, lastProgressAt: now, turnId: turnId, stepCount: 1)
                emit(
                    phase: .working,
                    sessionId: resolved.sessionId,
                    title: resolved.title,
                    detail: isCloud ? "Codex 云端任务正在思考与执行中…" : "GPT / Codex 正在思考与执行中…",
                    replacesSessionIds: tid == resolved.sessionId ? [] : [tid]
                )
            }
        }
    }

    private func reconcileActiveCloudTurns() {
        guard !activeCloudTurns.isEmpty else { return }
        let appRunning = (HarnessKind.gpt.findRunningMainApp() != nil)
        let now = Date()
        let staleTimeoutSec: TimeInterval = 900.0 // 15 min silence safety-net
        var expiredIds: [String] = []
        for (tid, track) in activeCloudTurns {
            if !appRunning || now.timeIntervalSince(track.lastProgressAt) > staleTimeoutSec {
                expiredIds.append(tid)
            }
        }
        for tid in expiredIds {
            activeCloudTurns.removeValue(forKey: tid)
            let resolved = resolveThreadInfo(rawId: tid)
            emit(
                phase: .idle,
                sessionId: resolved.sessionId,
                replacesSessionIds: tid == resolved.sessionId ? [] : [tid],
                silent: true
            )
        }
    }

    private func clearActiveCloudTurn(rawId: String, canonicalId: String) {
        if !rawId.isEmpty { activeCloudTurns.removeValue(forKey: rawId) }
        if !canonicalId.isEmpty { activeCloudTurns.removeValue(forKey: canonicalId) }
    }

    private func rememberDurableCloudThread(_ tid: String, explicit: Bool = false) {
        if durableCloudThreads.count > 200 {
            durableCloudThreads.removeAll(keepingCapacity: true)
        }
        durableCloudThreads.insert(tid)
        if explicit {
            if explicitDurableCloudThreads.count > 200 {
                explicitDurableCloudThreads.removeAll(keepingCapacity: true)
            }
            explicitDurableCloudThreads.insert(tid)
        }
    }

    private func isTrackableCloudThreadId(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != "null",
              trimmed != "undefined",
              !trimmed.hasPrefix("local-chatgpt:"),
              !trimmed.hasPrefix("client-new-thread:") else {
            return false
        }
        return true
    }

    // MARK: - Live ChatGPT Streaming Turns (codex.db active_chat_turns)

    private func pollActiveChatTurns() {
        // Return early on transient SQLite lock/failure (`nil`) so a 250ms WAL lock NEVER looks like "all turns finished"!
        guard let currentMap = queryActiveChatTurns() else { return }

        var nextTurns: [String: ActiveChatTurnTrack] = [:]
        for (tid, ms) in currentMap {
            if var existing = activeChatTurns[tid] {
                let resolved = resolveThreadInfo(rawId: tid)
                if resolved.sessionId != existing.emittedSessionId {
                    let oldEmitted = existing.emittedSessionId
                    existing.emittedSessionId = resolved.sessionId
                    emit(
                        phase: .working,
                        sessionId: resolved.sessionId,
                        title: resolved.title,
                        detail: "GPT 正在思考与回复中…",
                        replacesSessionIds: [tid, oldEmitted],
                        silent: true
                    )
                }
                nextTurns[tid] = existing
            } else {
                let resolved = resolveThreadInfo(rawId: tid)
                clearRecentCompleted(rawId: tid, canonicalId: resolved.sessionId)
                nextTurns[tid] = ActiveChatTurnTrack(observedMs: ms, emittedSessionId: resolved.sessionId)
                emit(
                    phase: .working,
                    sessionId: resolved.sessionId,
                    title: resolved.title,
                    detail: "GPT 正在思考与回复中…",
                    replacesSessionIds: ["gpt-work-active", tid]
                )
            }
        }

        let appRunning = (HarnessKind.gpt.findRunningMainApp() != nil)
        for (tid, prevTrack) in activeChatTurns where currentMap[tid] == nil {
            let resolved = resolveThreadInfo(rawId: tid)
            let aliases = ["gpt-work-active", tid, prevTrack.emittedSessionId]
            resetLocalWorkRouteIfMatching(rawId: tid, canonicalId: resolved.sessionId)
            if appRunning {
                if !wasRecentlyCompleted(rawId: tid, canonicalId: resolved.sessionId, within: 12.0) {
                    markCompleted(rawId: tid, canonicalId: resolved.sessionId)
                    emit(
                        phase: .completed,
                        sessionId: resolved.sessionId,
                        title: resolved.title,
                        detail: "本轮回复已完成，点击切回 GPT",
                        eventId: "codex-chat-done-\(tid)-\(prevTrack.observedMs)",
                        replacesSessionIds: aliases
                    )
                } else if prevTrack.emittedSessionId != resolved.sessionId {
                    emit(
                        phase: .completed,
                        sessionId: resolved.sessionId,
                        title: resolved.title,
                        detail: "本轮回复已完成，点击切回 GPT",
                        replacesSessionIds: aliases,
                        silent: true
                    )
                }
            } else {
                emit(
                    phase: .idle,
                    sessionId: resolved.sessionId,
                    replacesSessionIds: aliases,
                    silent: true
                )
            }
        }

        activeChatTurns = nextTurns
    }

    private func queryActiveChatTurns() -> [String: Int64]? {
        guard let db = SQLiteReadOnly.open(path: codexDBPath, busyTimeoutMs: 250) else {
            return nil
        }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT thread_id, COALESCE(observed_at_ms, 0) FROM active_chat_turns", -1, &stmt, nil) == SQLITE_OK,
              let stmt = stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        var res: [String: Int64] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let tid = colText(stmt, 0)
            let ts = sqlite3_column_int64(stmt, 1)
            if !tid.isEmpty {
                res[tid] = ts
            }
        }
        return res
    }

    // MARK: - Local App-Server SQLite Logs (logs_2.sqlite)

    static func classifyLogsDBEvent(target: String, body: String) -> (phase: TaskPhase, extractedThreadId: String?)? {
        guard target.contains("codex_app_server") || target.contains("codex_core") else { return nil }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1) Protocol-first JSON parsing: inspect `method` directly so user/command text containing
        //    `approval_policy`, `requested_settings`, or `approvals_reviewer` NEVER suppresses a real prompt.
        if let jsonObj = extractJSONObject(from: trimmed) {
            if jsonObj["result"] != nil && jsonObj["method"] == nil {
                return nil // JSON-RPC response, never a request
            }
            if let method = (jsonObj["method"] as? String)?.lowercased() {
                let params = jsonObj["params"] as? [String: Any]
                let jsonTid = (params?["threadId"] as? String) ?? (params?["thread_id"] as? String)
                switch method {
                case "item/commandexecution/requestapproval",
                     "item/filechange/requestapproval",
                     "commandexecution/requestapproval",
                     "filechange/requestapproval",
                     "execcommandapproval",
                     "applypatchapproval":
                    return (.needsApproval, jsonTid)
                case "item/tool/requestuserinput",
                     "requestuserinput",
                     "mcpserver/elicitation/request",
                     "elicitation/create":
                    return (.needsInput, jsonTid)
                default:
                    return nil
                }
            }
            if let eventType = ((jsonObj["type"] as? String) ?? (jsonObj["event"] as? String))?.lowercased() {
                let jsonTid = (jsonObj["threadId"] as? String) ?? (jsonObj["thread_id"] as? String)
                switch eventType {
                case "exec_approval_request",
                     "apply_patch_approval_request",
                     "approval_request",
                     "approval_requested":
                    return (.needsApproval, jsonTid)
                case "request_user_input",
                     "request_user_input_async",
                     "elicitation_request",
                     "ask_user_question":
                    return (.needsInput, jsonTid)
                default:
                    return nil
                }
            }
        }

        let lower = trimmed.lowercased()

        // 2) Reject routine `TurnInput` submissions and approval *responses/replies* explicitly.
        if target.contains("codex_core::session::handlers")
            && (lower.contains("operation=\"turn_input\"") || lower.contains("op=turninput")) {
            return nil
        }
        if lower.contains("execapprovalresponse")
            || lower.contains("patchapprovalresponse")
            || lower.contains("approval_response")
            || lower.contains("approval_decision")
            || lower.contains("approval_resolved")
            || lower.contains("op=execapproval")
            || lower.contains("op=patchapproval")
            || lower.contains("operation=\"exec_approval\"")
            || lower.contains("operation=\"patch_approval\"") {
            return nil
        }

        // 3) Structured non-JSON protocol token match (covers snake_case, camelCase, and legacy RPCs;
        //    intentionally avoids bare `execapproval` / `request`+`approval` substring collisions).
        let isRealApproval = lower.contains("item/commandexecution/requestapproval")
            || lower.contains("item/filechange/requestapproval")
            || lower.contains("commandexecution/requestapproval")
            || lower.contains("filechange/requestapproval")
            || lower.contains("exec_approval_request")
            || lower.contains("apply_patch_approval_request")
            || lower.contains("execapprovalrequest")
            || lower.contains("applypatchapprovalrequest")
            || lower.contains("patchapprovalrequest")
            || lower.contains("execcommandapproval")
            || lower.contains("applypatchapproval")
            || lower.contains("approval_asked")
            || lower.contains("approval_request")
            || lower.contains("approval_requested")
            || lower.contains("approval requested")
            || lower.contains("request_approval")
            || lower.contains("ask_for_approval")
        if isRealApproval {
            return (.needsApproval, nil)
        }

        let isRealUserInput = lower.contains("item/tool/requestuserinput")
            || lower.contains("mcpserver/elicitation/request")
            || lower.contains("elicitation/create")
            || lower.contains("elicitation_request")
            || lower.contains("elicitation request")
            || lower.contains("request_user_input")
            || lower.contains("request_user_input_async")
            || lower.contains("requestuserinput")
            || lower.contains("ask_user_question")
        if isRealUserInput {
            return (.needsInput, nil)
        }

        return nil
    }

    private static func extractJSONObject(from text: String) -> [String: Any]? {
        if text.hasPrefix("{"), let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end else { return nil }
        let slice = String(text[start...end])
        guard let data = slice.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private func pollLogsDatabase() {
        guard lastLogRowId >= 0,
              let db = SQLiteReadOnly.open(path: logsDBPath, busyTimeoutMs: 250) else {
            return
        }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT id, target, feedback_log_body, thread_id
        FROM logs
        WHERE id > ?
        ORDER BY id ASC
        LIMIT 120
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, lastLogRowId)

        while sqlite3_step(stmt) == SQLITE_ROW {
            let rowId = sqlite3_column_int64(stmt, 0)
            lastLogRowId = max(lastLogRowId, rowId)
            let target = colText(stmt, 1)
            let body = colText(stmt, 2)
            let dbThreadId = colText(stmt, 3)

            guard let match = Self.classifyLogsDBEvent(target: target, body: body) else { continue }
            let rawThreadId = !dbThreadId.isEmpty ? dbThreadId : (match.extractedThreadId ?? "")
            guard !rawThreadId.isEmpty else { continue }

            let effectiveThreadId = rootAncestorThreadId(for: rawThreadId)
            let resolved = resolveThreadInfo(rawId: effectiveThreadId)

            if match.phase == .needsApproval {
                markPrompted(rawId: effectiveThreadId, canonicalId: resolved.sessionId)
                emit(
                    phase: .needsApproval,
                    sessionId: resolved.sessionId,
                    title: resolved.title,
                    detail: "GPT / Codex 请求你的执行授权",
                    eventId: "codex-log-appr-\(rowId)"
                )
            } else if match.phase == .needsInput {
                markPrompted(rawId: effectiveThreadId, canonicalId: resolved.sessionId)
                emit(
                    phase: .needsInput,
                    sessionId: resolved.sessionId,
                    title: resolved.title,
                    detail: "GPT / Codex 正在等待你的输入确认",
                    eventId: "codex-log-ask-\(rowId)"
                )
            }
        }
    }

    private func queryMaxLogRowId() -> Int64 {
        guard let db = SQLiteReadOnly.open(path: logsDBPath, busyTimeoutMs: 250) else {
            return -1
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(id), 0) FROM logs", -1, &stmt, nil) == SQLITE_OK,
              let stmt = stmt else { return -1 }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int64(stmt, 0)
        }
        return 0
    }

    // MARK: - Thread Title, Async Status & Durable-to-ChatGPT ID Resolution

    private func handleAsyncTransitions(_ items: [(threadId: String, title: String, status: Int)]) {
        for item in items {
            if item.status == 3 {
                clearRecentCompleted(rawId: item.threadId, canonicalId: item.threadId)
                emit(
                    phase: .working,
                    sessionId: item.threadId,
                    title: item.title,
                    detail: "GPT 后台任务正在执行中…"
                )
            } else if item.status == 4 {
                if !wasRecentlyCompleted(rawId: item.threadId, canonicalId: item.threadId, within: 12.0) {
                    markCompleted(rawId: item.threadId, canonicalId: item.threadId)
                    emit(
                        phase: .completed,
                        sessionId: item.threadId,
                        title: item.title,
                        detail: "后台对话已完成，点击切回 GPT 查看",
                        eventId: "codex-async4-\(item.threadId)-\(Int(Date().timeIntervalSince1970))"
                    )
                }
            }
        }
    }

    private func refreshThreadCatalog(emitAsyncTransitions: Bool) -> [(threadId: String, title: String, status: Int)] {
        var newChatGPTMeta: [ChatGPTThreadMeta] = []
        var asyncTransitions: [(threadId: String, title: String, status: Int)] = []
        var seenCatalogIds: Set<String> = []
        var seenChatGPTIds: Set<String> = []
        var openedCatalogDB = false
        let nowEpoch = Date().timeIntervalSince1970

        // 1) Primary modern catalog: ~/.codex/sqlite/codex.db (contains ALL ChatGPT Work/cloud + local Codex threads)
        if let db = SQLiteReadOnly.open(path: codexDBPath, busyTimeoutMs: 250) {
            openedCatalogDB = true
            defer { sqlite3_close(db) }
            let sql = """
            SELECT thread_id, display_title, source_kind, COALESCE(chatgpt_async_status, 0), COALESCE(source_updated_at, source_recency_at, 0)
            FROM local_thread_catalog
            ORDER BY COALESCE(source_updated_at, source_recency_at, 0) DESC
            LIMIT 100
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = colText(stmt, 0)
                    let ti = colText(stmt, 1).truncated(40)
                    let kind = colText(stmt, 2)
                    let asyncSt = Int(sqlite3_column_int(stmt, 3))
                    let updatedAt = sqlite3_column_double(stmt, 4)
                    guard !id.isEmpty else { continue }
                    seenCatalogIds.insert(id)
                    if kind == "chatgpt" {
                        seenChatGPTIds.insert(id)
                    }

                    if !ti.isEmpty {
                        let prevTitle = threadTitles[id]
                        threadTitles[id] = ti
                        if initialized && prevTitle != ti {
                            DispatchQueue.main.async {
                                PetStore.shared.updateSessionTitle(harness: .gpt, sessionId: id, title: ti)
                            }
                            for (durId, mappedChatId) in durableToChatGPT where mappedChatId == id {
                                DispatchQueue.main.async {
                                    PetStore.shared.updateSessionTitle(harness: .gpt, sessionId: durId, title: ti)
                                }
                            }
                        }
                    }

                    // Register EVERY `chatgpt` thread for prefix-epoch matching even if `display_title` is still empty
                    // (`pending_observed_title = 1` before async title generation finishes)!
                    if kind == "chatgpt", let epoch = hexPrefixEpoch(id) {
                        newChatGPTMeta.append(ChatGPTThreadMeta(prefixEpoch: epoch, threadId: id, title: ti.isEmpty ? (threadTitles[id] ?? "") : ti))
                    }

                    let prevSt = threadAsyncStatuses[id]
                    threadAsyncStatuses[id] = asyncSt
                    if emitAsyncTransitions && (asyncSt == 3 || asyncSt == 4) {
                        let transitioned = (prevSt != nil && prevSt != asyncSt)
                        let brandNewRecent = (prevSt == nil && updatedAt > nowEpoch - 90)
                        if transitioned || brandNewRecent {
                            let display = ti.isEmpty ? (threadTitles[id] ?? "GPT / ChatGPT 会话") : ti
                            asyncTransitions.append((id, display, asyncSt))
                        }
                    }
                }
            }
        }
        if openedCatalogDB {
            codexCatalogIds = seenCatalogIds
            chatgptCatalogIds = seenChatGPTIds
            chatgptThreads = newChatGPTMeta
        }

        // 2) Legacy local Codex fallback & unbounded subagent parent mapping: ~/.codex/state_5.sqlite
        if let db = SQLiteReadOnly.open(path: stateDBPath, busyTimeoutMs: 250) {
            defer { sqlite3_close(db) }
            // Dedicated unbounded query so historical subagent -> parent edges are never truncated by LIMIT 60
            var parentStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT id, COALESCE(source, '') FROM threads WHERE source LIKE '%parent_thread_id%'", -1, &parentStmt, nil) == SQLITE_OK,
               let parentStmt = parentStmt {
                defer { sqlite3_finalize(parentStmt) }
                while sqlite3_step(parentStmt) == SQLITE_ROW {
                    let id = colText(parentStmt, 0)
                    let source = colText(parentStmt, 1)
                    guard !id.isEmpty,
                          let data = source.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let parentId = extractSubagentParentId(from: obj),
                          parentId != id else { continue }
                    subagentParentMap[id] = parentId
                }
            }

            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT id, title FROM threads ORDER BY updated_at DESC LIMIT 60", -1, &stmt, nil) == SQLITE_OK,
               let stmt = stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = colText(stmt, 0)
                    let ti = colText(stmt, 1).truncated(40)
                    guard !id.isEmpty && !ti.isEmpty && !codexCatalogIds.contains(id) else { continue }
                    let prevTitle = threadTitles[id]
                    if prevTitle != ti {
                        threadTitles[id] = ti
                        if initialized {
                            DispatchQueue.main.async {
                                PetStore.shared.updateSessionTitle(harness: .gpt, sessionId: id, title: ti)
                            }
                        }
                    }
                }
            }
        }

        return asyncTransitions
    }

    /// Maps a raw Codex/durable threadId (e.g. `6b23a47c-0624-...`) to its user-visible ChatGPT
    /// conversation ID & title (`6b23a47b-1100-...`, "猫粮喂食量公式") across:
    /// 1) Cached `durableToChatGPT` bindings,
    /// 2) `codex.db` `local_thread_catalog` + live `IAB_LIFECYCLE` route IDs (`currentLoadedConvId` / `activeWorkSessionId`)
    ///    even BEFORE `codex.db` flushes (~350ms after `turn-complete`),
    /// 3) Active local Work session fallback when a durable turn executes inside an older existing ChatGPT conversation (`delta > 5s`).
    private func resolveThreadInfo(rawId: String, allowActiveWorkFallback: Bool = false) -> (sessionId: String, title: String) {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "GPT / Codex 会话") }

        if let mapped = durableToChatGPT[trimmed] {
            let t = threadTitles[mapped]
            return (mapped, (t?.isEmpty == false) ? t! : "GPT / ChatGPT 会话")
        }

        if let exactTitle = threadTitles[trimmed], !exactTitle.isEmpty {
            return (trimmed, exactTitle)
        }
        if codexCatalogIds.contains(trimmed) || trimmed.hasPrefix("01") {
            return (trimmed, "GPT / Codex 会话")
        }

        if let epoch = hexPrefixEpoch(trimmed) {
            var candidates = chatgptThreads
            for liveId in [currentLoadedConvId, activeWorkSessionId] {
                guard !liveId.isEmpty,
                      liveId != "gpt-work-active",
                      !liveId.hasPrefix("01"),
                      !candidates.contains(where: { $0.threadId == liveId }),
                      let liveEpoch = hexPrefixEpoch(liveId) else {
                    continue
                }
                candidates.append(ChatGPTThreadMeta(prefixEpoch: liveEpoch, threadId: liveId, title: threadTitles[liveId] ?? ""))
            }

            var best: (delta: UInt32, meta: ChatGPTThreadMeta)?
            for meta in candidates {
                let delta = epoch >= meta.prefixEpoch ? (epoch - meta.prefixEpoch) : (meta.prefixEpoch - epoch)
                if delta <= 5 {
                    if best == nil || delta < best!.delta {
                        best = (delta, meta)
                    }
                }
            }
            if let match = best?.meta {
                rememberDurableMapping(durableId: trimmed, chatgptId: match.threadId)
                let resolvedTitle = !match.title.isEmpty
                    ? match.title
                    : (threadTitles[match.threadId] ?? "GPT / ChatGPT 会话")
                return (match.threadId, resolvedTitle.isEmpty ? "GPT / ChatGPT 会话" : resolvedTitle)
            }
        }

        // If a durable notification arrives for an older existing ChatGPT conversation (created >5s before this Work turn),
        // bind it to the currently active local Work conversation route when unambiguous.
        if allowActiveWorkFallback && !trimmed.hasPrefix("01") && !codexCatalogIds.contains(trimmed) {
            let workTarget: String
            if !activeWorkSessionId.isEmpty && activeWorkSessionId != "gpt-work-active" {
                workTarget = activeWorkSessionId
            } else if localWorkRouteActive && !currentLoadedConvId.isEmpty {
                workTarget = currentLoadedConvId
            } else {
                workTarget = ""
            }
            if !workTarget.isEmpty && workTarget != trimmed {
                rememberDurableMapping(durableId: trimmed, chatgptId: workTarget)
                let t = threadTitles[workTarget]
                return (workTarget, (t?.isEmpty == false) ? t! : "GPT / ChatGPT 会话")
            }
        }

        return (trimmed, durableCloudThreads.contains(trimmed) ? "Codex 云端任务" : "GPT / Codex 会话")
    }

    private func rememberDurableMapping(durableId: String, chatgptId: String) {
        guard !durableId.isEmpty, !chatgptId.isEmpty, durableId != chatgptId else { return }
        durableToChatGPT[durableId] = chatgptId
        if durableToChatGPT.count > 400 {
            durableToChatGPT.removeAll(keepingCapacity: true)
            durableToChatGPT[durableId] = chatgptId
        }
    }

    private func hexPrefixEpoch(_ uuid: String) -> UInt32? {
        guard uuid.count >= 8 else { return nil }
        let prefix = String(uuid.prefix(8))
        return UInt32(prefix, radix: 16)
    }

    // MARK: - Deduplication Helpers

    private func resetLocalWorkRouteIfMatching(rawId: String, canonicalId: String) {
        let matchesActive = activeWorkSessionId.isEmpty
            || activeWorkSessionId == "gpt-work-active"
            || (!canonicalId.isEmpty && activeWorkSessionId == canonicalId)
            || (!rawId.isEmpty && activeWorkSessionId == rawId)
        if matchesActive {
            localWorkRouteActive = false
            localWorkRoutePreparedAt = .distantPast
            activeWorkSessionId = ""
        }
    }

    private func markCompleted(rawId: String, canonicalId: String) {
        let now = Date()
        if !rawId.isEmpty { recentCompletedAt[rawId] = now }
        if !canonicalId.isEmpty { recentCompletedAt[canonicalId] = now }
        pruneOldTimestamps(&recentCompletedAt, maxAge: 60)
    }

    private func clearRecentCompleted(rawId: String, canonicalId: String) {
        if !rawId.isEmpty { recentCompletedAt.removeValue(forKey: rawId) }
        if !canonicalId.isEmpty { recentCompletedAt.removeValue(forKey: canonicalId) }
    }

    private func wasRecentlyCompleted(rawId: String, canonicalId: String, within seconds: TimeInterval) -> Bool {
        let now = Date()
        if !rawId.isEmpty, let t = recentCompletedAt[rawId], now.timeIntervalSince(t) < seconds { return true }
        if !canonicalId.isEmpty, let t = recentCompletedAt[canonicalId], now.timeIntervalSince(t) < seconds { return true }
        return false
    }

    private func markPrompted(rawId: String, canonicalId: String) {
        let now = Date()
        if !rawId.isEmpty { recentPromptAt[rawId] = now }
        if !canonicalId.isEmpty { recentPromptAt[canonicalId] = now }
        pruneOldTimestamps(&recentPromptAt, maxAge: 60)
    }

    private func wasRecentlyPrompted(rawId: String, canonicalId: String, within seconds: TimeInterval) -> Bool {
        let now = Date()
        if !rawId.isEmpty, let t = recentPromptAt[rawId], now.timeIntervalSince(t) < seconds { return true }
        if !canonicalId.isEmpty, let t = recentPromptAt[canonicalId], now.timeIntervalSince(t) < seconds { return true }
        return false
    }

    private func pruneOldTimestamps(_ map: inout [String: Date], maxAge: TimeInterval) {
        guard map.count > 40 else { return }
        let now = Date()
        map = map.filter { now.timeIntervalSince($0.value) <= maxAge }
    }

    // MARK: - File Discovery & Log Parsing

    private func findRecentDesktopLogs(limit: Int) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: desktopLogsDir.path) else { return [] }

        // Only inspect the newest 2 year / month / day folders (fast, handles UTC midnight rollover)
        let years = sortedSubdirsDesc(of: desktopLogsDir).prefix(2)
        var dayDirs: [URL] = []
        for y in years {
            for m in sortedSubdirsDesc(of: y).prefix(2) {
                for d in sortedSubdirsDesc(of: m).prefix(3) {
                    dayDirs.append(d)
                }
            }
        }

        var found: [(URL, Date)] = []
        for dayDir in dayDirs.prefix(3) {
            guard let items = try? fm.contentsOfDirectory(
                at: dayDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items {
                guard url.pathExtension == "log",
                      url.lastPathComponent.hasPrefix("codex-desktop-") else { continue }
                let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let sz = rv?.fileSize ?? 0
                if sz <= 0 { continue }
                let mtime = rv?.contentModificationDate ?? .distantPast
                found.append((url, mtime))
            }
        }
        // Process selected recent logs in chronological (oldest -> newest) order so log rotations never reorder events
        return found.sorted { $0.1 > $1.1 }.prefix(limit).reversed().map { $0.0 }
    }

    private func sortedSubdirsDesc(of dir: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func findRecentRollouts(limit: Int) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sessionsDir.path) else { return [] }

        // Only inspect the newest YYYY/MM/DD date folders (prunes >95% historical rollout scans)
        let years = sortedSubdirsDesc(of: sessionsDir).prefix(2)
        var dayDirs: [URL] = []
        for y in years {
            for m in sortedSubdirsDesc(of: y).prefix(2) {
                for d in sortedSubdirsDesc(of: m).prefix(4) {
                    dayDirs.append(d)
                }
            }
        }
        let searchDirs = dayDirs.isEmpty ? [sessionsDir] : Array(dayDirs.prefix(4))

        var found: [(URL, Date)] = []
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items {
                guard url.pathExtension == "jsonl",
                      url.lastPathComponent.hasPrefix("rollout-") else { continue }
                let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                if (rv?.fileSize ?? 0) <= 0 { continue }
                let mtime = rv?.contentModificationDate ?? .distantPast
                found.append((url, mtime))
            }
        }
        // Process selected recent logs in chronological (oldest -> newest) order so log rotations never reorder events
        return found.sorted { $0.1 > $1.1 }.prefix(limit).reversed().map { $0.0 }
    }

    private func extractKV(from line: String, key: String) -> String {
        let needle = "\(key)="
        guard let range = line.range(of: needle) else { return "" }
        let after = line[range.upperBound...]
        if let end = after.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }) {
            return String(after[..<end])
        }
        return String(after)
    }

    /// Parses `notificationId=turn-["acct","user","durable","<convId>","<turnId>"]`
    private func extractNotificationIdParts(from line: String) -> [String] {
        guard let range = line.range(of: "notificationId=") else { return [] }
        let after = line[range.upperBound...]
        guard let open = after.firstIndex(of: "["),
              let close = after[open...].firstIndex(of: "]") else { return [] }
        let jsonSlice = String(after[open...close])
        guard let data = jsonSlice.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return arr
    }

    private func inferThreadId(from fileName: String) -> String {
        // rollout-2026-12-03T23-25-54-<uuid>.jsonl
        let stem = fileName.replacingOccurrences(of: ".jsonl", with: "")
        let parts = stem.split(separator: "-")
        if parts.count >= 5 {
            return parts.suffix(5).joined(separator: "-")
        }
        return stem
    }

    private func extractCodexQuestion(_ raw: Any?) -> String {
        if let str = raw as? String,
           let d = str.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let qs = obj["questions"] as? [[String: Any]], let q = qs.first?["question"] as? String {
                return q.truncated(64)
            }
            if let q = obj["question"] as? String ?? obj["prompt"] as? String {
                return q.truncated(64)
            }
        }
        return ""
    }

    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cstr)
    }
}
