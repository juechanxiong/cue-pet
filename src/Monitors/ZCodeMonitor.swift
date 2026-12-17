import AppKit
import Foundation
import SQLite3

/// Monitors ZCode (`ZCode.app` / `zcode-cli`, Zhipu GLM official desktop & CLI harness) in real time via:
/// 1) `~/.zcode/v2/logs/YYYY-MM-DD.log` — Desktop Host `[mobile-push]` lifecycle events
///    (`kind`: `"approval"` / `"question"` / `"plan"` `:open` & `:resolved`, `"task_completed"`, `"task_failed"`)
///    and `[cua-pip-session]` / `[ttft]` real-time turn boundaries (`turn-started` / `turn-ended`).
/// 2) `~/.zcode/cli/log/zcode-YYYY-MM-DD.jsonl` — Agent runtime structured JSONL telemetry
///    (`turn.started`, `tool.call.started`, `tool.permission.resolved`, `tool.permission.denied`,
///     `tool.call.completed`, `tool.call.failed`, `turn.completed`, `turn.failed`, `session_title_updated`).
/// 3) `~/.zcode/cli/db/db.sqlite` (`session`, `part`, `turn_usage`) + `~/.zcode/v2/tasks-index.sqlite` (`tasks`)
///    for human-readable titles, subagent filtering, active pending tool names (`"status":"pending"`), and CLI fallback.
final class ZCodeMonitor {
    private struct TaskSnap {
        var status: String
        var outcome: String
        var unreadAt: Int64
        var updatedAt: Int64
        var title: String
    }

    private struct TurnSnap {
        var status: String
        var completedAt: Int64
    }

    private struct SessionMeta {
        var title: String
        var isSubagent: Bool
    }

    private struct PendingInteraction {
        var phase: TaskPhase
        var detail: String
        var eventId: String
    }

    private struct TailCursor {
        var path: String = ""
        var offset: UInt64 = 0
        var remainder: Data = Data()
    }

    private let queue = DispatchQueue(label: "com.agy.harnesspet.zcode")
    private let zcodeHome: URL
    private let tasksDBPath: String
    private let cliDBPath: String
    private let v2LogsDir: URL
    private let cliLogsDir: URL

    private var timer: DispatchSourceTimer?
    private var v2Cursor = TailCursor()
    private var cliCursor = TailCursor()

    private var taskSnaps: [String: TaskSnap] = [:]
    private var turnSnaps: [String: TurnSnap] = [:]
    private var sessionMetas: [String: SessionMeta] = [:]

    /// Currently active turns: `sessionId -> turnId`
    private var activeTurns: [String: String] = [:]
    /// Currently executing tools per session: `sessionId -> [toolCallId: toolName]`
    private var activeTools: [String: [String: String]] = [:]
    /// Unresolved user-attention prompts per session: `sessionId -> [interactionKey: PendingInteraction]`
    private var pendingInteractions: [String: [String: PendingInteraction]] = [:]
    /// Deduplicates `[mobile-push] event generated` / `event skipped` / `dispatch` sharing the same `event_id`
    private var seenMobilePushIds: Set<String> = []
    private var seenMobilePushOrder: [String] = []
    /// Per-session completion cooldown so `v2/logs`, `cli/log`, and `db.sqlite` don't double-fire for the same turn
    private var recentCompletedAt: [String: Date] = [:]

    private var initialized = false

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let envHome = ProcessInfo.processInfo.environment["ZCODE_HOME"]
        self.zcodeHome = envHome.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".zcode", isDirectory: true)
        self.tasksDBPath = zcodeHome.appendingPathComponent("v2/tasks-index.sqlite").path
        self.cliDBPath = zcodeHome.appendingPathComponent("cli/db/db.sqlite").path
        self.v2LogsDir = zcodeHome.appendingPathComponent("v2/logs", isDirectory: true)
        self.cliLogsDir = zcodeHome.appendingPathComponent("cli/log", isDirectory: true)
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.75, leeway: .milliseconds(150))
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
        refreshSessionMetas()
        if !initialized {
            seedInitialState()
            initialized = true
            return
        }
        tailCLILog(seedOnly: false)
        tailV2Log(seedOnly: false)
        pollPendingPartsForActiveTurns()
        pollCLIDatabase()
        pollTasksIndexDatabase()
    }

    // MARK: - Startup Seeding (Reconstruct in-flight turns & open prompts without replaying old completions)

    private func seedInitialState() {
        // 1) Seed DB snapshots first
        if let db = openReadOnly(cliDBPath) {
            defer { sqlite3_close(db) }
            let sql = "SELECT session_id, turn_id, COALESCE(status, ''), COALESCE(completed_at, 0) FROM turn_usage ORDER BY started_at DESC LIMIT 40"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let sid = normalizeSessionId(colText(stmt, 0))
                    let tid = colText(stmt, 1)
                    let st = colText(stmt, 2).lowercased()
                    let comp = sqlite3_column_int64(stmt, 3)
                    if !sid.isEmpty && !tid.isEmpty {
                        turnSnaps["\(sid):\(tid)"] = TurnSnap(status: st, completedAt: comp)
                    }
                }
            }
        }

        if let db = openReadOnly(tasksDBPath) {
            defer { sqlite3_close(db) }
            let sql = """
            SELECT task_id,
                   COALESCE(NULLIF(title, ''), NULLIF(cli_title, ''), ''),
                   COALESCE(task_status, ''),
                   COALESCE(cli_last_outcome, ''),
                   COALESCE(unread_at, 0),
                   MAX(COALESCE(updated_at, 0), COALESCE(cli_updated_at, 0))
            FROM tasks
            WHERE COALESCE(deleted, 0) = 0 AND COALESCE(cli_deleted, 0) = 0
            ORDER BY 6 DESC
            LIMIT 40
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = normalizeSessionId(colText(stmt, 0))
                    let ti = colText(stmt, 1)
                    let st = colText(stmt, 2).lowercased()
                    let out = colText(stmt, 3).lowercased()
                    let unread = sqlite3_column_int64(stmt, 4)
                    let upd = sqlite3_column_int64(stmt, 5)
                    guard !id.isEmpty else { continue }
                    taskSnaps[id] = TaskSnap(status: st, outcome: out, unreadAt: unread, updatedAt: upd, title: ti)
                    if !ti.isEmpty, (sessionMetas[id]?.title.isEmpty ?? true) {
                        let prevSub = sessionMetas[id]?.isSubagent ?? false
                        sessionMetas[id] = SessionMeta(title: ti.truncated(40), isSubagent: prevSub)
                    }
                }
            }
        }

        // 2) Fast-scan last 192 KB of today's logs in `seedOnly` mode to catch any turn/prompt currently active right now
        if let cliPath = latestLogFile(in: cliLogsDir, prefix: "zcode-", suffix: ".jsonl") {
            let size = fileSize(cliPath)
            let startOffset = size > 196_608 ? (size - 196_608) : 0
            cliCursor = TailCursor(path: cliPath, offset: startOffset, remainder: Data())
            tailCLILog(seedOnly: true, dropFirstPartialLine: startOffset > 0)
        }
        if let v2Path = latestLogFile(in: v2LogsDir, prefix: "", suffix: ".log") {
            let size = fileSize(v2Path)
            let startOffset = size > 196_608 ? (size - 196_608) : 0
            v2Cursor = TailCursor(path: v2Path, offset: startOffset, remainder: Data())
            tailV2Log(seedOnly: true, dropFirstPartialLine: startOffset > 0)
        }

        // 3) Emit initial live state ONLY for sessions still actively running or waiting for user input/approval
        for (sid, _) in activeTurns {
            let isSub = sessionMetas[sid]?.isSubagent ?? false
            let title = resolvedTitle(for: sid)
            if let topPending = topInteraction(for: sid) {
                emit(
                    phase: topPending.phase,
                    sessionId: sid,
                    title: title,
                    detail: topPending.detail,
                    eventId: topPending.eventId,
                    isSubagent: isSub
                )
            } else {
                emit(
                    phase: .working,
                    sessionId: sid,
                    title: title,
                    detail: currentWorkingDetail(for: sid),
                    isSubagent: isSub,
                    silent: true
                )
            }
        }
        for (sid, interactions) in pendingInteractions where activeTurns[sid] == nil && !interactions.isEmpty {
            if let topPending = topInteraction(for: sid) {
                let isSub = sessionMetas[sid]?.isSubagent ?? false
                emit(
                    phase: topPending.phase,
                    sessionId: sid,
                    title: resolvedTitle(for: sid),
                    detail: topPending.detail,
                    eventId: topPending.eventId,
                    isSubagent: isSub
                )
            }
        }
    }

    private func emit(
        phase: TaskPhase,
        sessionId: String,
        title: String = "",
        detail: String = "",
        eventId: String? = nil,
        isSubagent: Bool = false,
        isProgressUpdate: Bool = false,
        silent: Bool = false
    ) {
        PetStore.shared.ingest(
            harness: .glm,
            hostHarness: .glm,
            phase: phase,
            sessionId: sessionId,
            title: title,
            detail: detail,
            eventId: eventId,
            isSubagent: isSubagent,
            isProgressUpdate: isProgressUpdate,
            silent: silent
        )
    }

    // MARK: - 1) Real-Time CLI JSONL Tail (`~/.zcode/cli/log/zcode-YYYY-MM-DD.jsonl`)

    private func tailCLILog(seedOnly: Bool, dropFirstPartialLine: Bool = false) {
        guard let latestPath = latestLogFile(in: cliLogsDir, prefix: "zcode-", suffix: ".jsonl") else { return }
        let lines = readNewLines(cursor: &cliCursor, targetPath: latestPath, dropFirstLine: dropFirstPartialLine)
        guard !lines.isEmpty else { return }

        for line in lines {
            // Fast pre-filter before JSON parsing
            guard line.contains("\"turn.") || line.contains("\"tool.") || line.contains("sessionEventType") else {
                continue
            }
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            let rawSid = (obj["sessionId"] as? String) ?? ""
            let sid = normalizeSessionId(rawSid)
            guard !sid.isEmpty else { continue }

            let event = (obj["event"] as? String) ?? ""
            let turnId = (obj["turnId"] as? String) ?? ""
            let status = ((obj["status"] as? String) ?? "").lowercased()
            let ctx = obj["context"] as? [String: Any]
            let sessionEventType = (ctx?["sessionEventType"] as? String) ?? ""

            if event == "turn.started" || (event == "session.event.persistence.completed" && sessionEventType == "turn_started") {
                handleTurnStarted(sessionId: sid, turnId: turnId, seedOnly: seedOnly)
                continue
            }

            if event == "tool.call.started" {
                let callId = (obj["toolCallId"] as? String) ?? UUID().uuidString
                let toolName = (ctx?["toolName"] as? String) ?? ""
                handleToolStarted(sessionId: sid, callId: callId, toolName: toolName, seedOnly: seedOnly)
                continue
            }

            if event == "tool.permission.resolved" || event == "tool.permission.denied" {
                let reqId = (obj["requestId"] as? String) ?? (ctx?["requestId"] as? String) ?? ""
                handlePermissionResolved(sessionId: sid, requestId: reqId, seedOnly: seedOnly)
                continue
            }

            if event == "tool.call.completed" || event == "tool.call.failed" {
                let callId = (obj["toolCallId"] as? String) ?? ""
                handleToolFinished(sessionId: sid, callId: callId, seedOnly: seedOnly)
                continue
            }

            if event == "turn.completed" {
                let cancelled = (status == "cancelled" || status == "interrupted")
                handleTurnFinished(sessionId: sid, turnId: turnId, failed: false, cancelled: cancelled, seedOnly: seedOnly)
                continue
            }

            if event == "turn.failed" || event == "turn.failure" {
                let errMsg = ((obj["errorMessage"] as? String) ?? (obj["message"] as? String) ?? "").lowercased()
                let cancelled = (status == "cancelled" || status == "interrupted" || errMsg.contains("turncancelled"))
                handleTurnFinished(sessionId: sid, turnId: turnId, failed: !cancelled, cancelled: cancelled, seedOnly: seedOnly)
                continue
            }

            if sessionEventType == "session_title_updated" && event == "session.event.persistence.completed" {
                refreshSessionMetas()
                if !seedOnly, let newTitle = sessionMetas[sid]?.title, !newTitle.isEmpty {
                    PetStore.shared.updateSessionTitle(harness: .glm, sessionId: sid, title: newTitle)
                }
            }
        }
    }

    // MARK: - 2) Real-Time Desktop Host V2 Log Tail (`~/.zcode/v2/logs/YYYY-MM-DD.log`)

    private func tailV2Log(seedOnly: Bool, dropFirstPartialLine: Bool = false) {
        guard let latestPath = latestLogFile(in: v2LogsDir, prefix: "", suffix: ".log") else { return }
        let lines = readNewLines(cursor: &v2Cursor, targetPath: latestPath, dropFirstLine: dropFirstPartialLine)
        guard !lines.isEmpty else { return }

        for line in lines {
            // A) `[mobile-push] event generated {...}`, `[mobile-push] event skipped {...}`, `[mobile-push] dispatch {...}`
            if line.contains("[mobile-push]"),
               line.contains("event generated") || line.contains("event skipped") || line.contains("dispatch") {
                guard let json = extractTrailingJSONObject(from: line) else { continue }
                let reason = (json["reason"] as? String) ?? ""
                if reason == "zbot_dispatch" { continue }

                let eventId = (json["event_id"] as? String) ?? ""
                let sid = normalizeSessionId((json["session_id"] as? String) ?? "")
                let kind = ((json["kind"] as? String) ?? "").lowercased()
                let explicitState = ((json["event_state"] as? String) ?? "").lowercased()
                guard !sid.isEmpty && !kind.isEmpty && !eventId.isEmpty else { continue }

                let isResolved = (explicitState == "resolved") || eventId.hasSuffix(":resolved")
                let dedupKey = "\(eventId)|\(isResolved ? "resolved" : "open")"
                if !recordSeenMobilePushId(dedupKey) { continue }

                let baseKey = stripStateSuffix(from: eventId)

                switch kind {
                case "approval":
                    if isResolved {
                        handlePermissionResolved(sessionId: sid, requestId: baseKey, seedOnly: seedOnly)
                    } else {
                        handleInteractionOpened(
                            sessionId: sid,
                            key: baseKey,
                            phase: .needsApproval,
                            detail: approvalDetail(for: sid),
                            eventId: "zcode-appr-\(eventId)",
                            seedOnly: seedOnly
                        )
                    }

                case "question":
                    if isResolved {
                        resolveInteraction(sessionId: sid, key: baseKey, seedOnly: seedOnly)
                    } else {
                        handleInteractionOpened(
                            sessionId: sid,
                            key: baseKey,
                            phase: .needsInput,
                            detail: "ZCode 正在等待你的输入或回答",
                            eventId: "zcode-ask-\(eventId)",
                            seedOnly: seedOnly
                        )
                    }

                case "plan":
                    if isResolved {
                        resolveInteraction(sessionId: sid, key: baseKey, seedOnly: seedOnly)
                    } else {
                        handleInteractionOpened(
                            sessionId: sid,
                            key: baseKey,
                            phase: .needsInput,
                            detail: "ZCode 计划已就绪，等待你的确认",
                            eventId: "zcode-plan-\(eventId)",
                            seedOnly: seedOnly
                        )
                    }

                case "task_completed":
                    handleTurnFinished(sessionId: sid, turnId: eventId, failed: false, cancelled: false, seedOnly: seedOnly)

                case "task_failed":
                    handleTurnFinished(sessionId: sid, turnId: eventId, failed: true, cancelled: false, seedOnly: seedOnly)

                default:
                    break
                }
                continue
            }

            // B) `[cua-pip-session]` `turn-started` / `turn-ended` (ignore 30s `deferred turn-started expired` warnings!)
            if line.contains("[cua-pip-session]")
                && !line.contains("expired before transport")
                && (line.contains("\"turn-started\"") || line.contains("\"turn-ended\"")) {
                guard let json = extractTrailingJSONObject(from: line) else { continue }
                let sid = normalizeSessionId((json["sessionId"] as? String) ?? "")
                let kind = (json["kind"] as? String) ?? ""
                let tid = (json["turnId"] as? String) ?? ""
                guard !sid.isEmpty else { continue }

                if kind == "turn-started" {
                    handleTurnStarted(sessionId: sid, turnId: tid, seedOnly: seedOnly)
                } else if kind == "turn-ended" {
                    if seedOnly {
                        // During startup seeding, clear active turn if it already ended
                        activeTurns.removeValue(forKey: sid)
                        activeTools.removeValue(forKey: sid)
                        pendingInteractions.removeValue(forKey: sid)
                    } else {
                        // Runtime safety net: if a ZCode turn ended (e.g. user cancelled/interrupted or mobile-push
                        // is ineligible/skipped) and neither `cli/log` nor `mobile-push` closed `activeTurns[sid]`
                        // within 1.2s, reconcile SQLite once and clear any stranded `.working` state!
                        let expectedTurn = activeTurns[sid] ?? tid
                        queue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                            guard let self = self else { return }
                            self.pollCLIDatabase()
                            self.pollTasksIndexDatabase()
                            guard let curTurn = self.activeTurns[sid],
                                  (expectedTurn.isEmpty || curTurn == expectedTurn || curTurn == "active") else {
                                return
                            }
                            self.activeTurns.removeValue(forKey: sid)
                            self.activeTools.removeValue(forKey: sid)
                            self.pendingInteractions.removeValue(forKey: sid)
                            if !self.wasRecentlyCompleted(sid, within: 10.0) {
                                let isSub = self.sessionMetas[sid]?.isSubagent ?? false
                                self.emit(
                                    phase: .idle,
                                    sessionId: sid,
                                    title: self.resolvedTitle(for: sid),
                                    detail: "",
                                    isSubagent: isSub,
                                    silent: true
                                )
                            }
                        }
                    }
                }
                continue
            }

            // C) `[renderer] [ttft]` `"event":"ttft.dispatch"` — earliest UI send signal (even before CLI cold start completes)
            if line.contains("[ttft]") && line.contains("\"ttft.dispatch\"") {
                guard let json = extractTrailingJSONObject(from: line) else { continue }
                let sid = normalizeSessionId((json["sessionId"] as? String) ?? "")
                let cmdId = (json["commandId"] as? String) ?? ""
                if !sid.isEmpty {
                    handleTurnStarted(sessionId: sid, turnId: cmdId, seedOnly: seedOnly)
                }
            }
        }
    }

    // MARK: - Transition Handlers

    private func handleTurnStarted(sessionId: String, turnId: String, seedOnly: Bool) {
        let alreadyActiveSameTurn = (activeTurns[sessionId] != nil && (!turnId.isEmpty && activeTurns[sessionId] == turnId))
        clearCompleted(sessionId)
        activeTurns[sessionId] = turnId.isEmpty ? (activeTurns[sessionId] ?? "active") : turnId
        if !alreadyActiveSameTurn {
            pendingInteractions.removeValue(forKey: sessionId)
        }
        guard !seedOnly else { return }

        refreshSessionMetasIfMissing(sessionId)
        let isSub = sessionMetas[sessionId]?.isSubagent ?? false
        if let pending = topInteraction(for: sessionId) {
            emit(
                phase: pending.phase,
                sessionId: sessionId,
                title: resolvedTitle(for: sessionId),
                detail: pending.detail,
                eventId: pending.eventId,
                isSubagent: isSub
            )
        } else {
            emit(
                phase: .working,
                sessionId: sessionId,
                title: resolvedTitle(for: sessionId),
                detail: currentWorkingDetail(for: sessionId),
                isSubagent: isSub
            )
        }
    }

    private func handleToolStarted(sessionId: String, callId: String, toolName: String, seedOnly: Bool) {
        if activeTurns[sessionId] == nil {
            activeTurns[sessionId] = "active"
        }
        clearCompleted(sessionId)

        if isInteractiveQuestionTool(toolName) {
            handleInteractionOpened(
                sessionId: sessionId,
                key: "tool:\(callId)",
                phase: .needsInput,
                detail: "ZCode 正在等待你的输入或回答",
                eventId: "zcode-q-\(callId)",
                seedOnly: seedOnly
            )
            return
        }

        if !toolName.isEmpty {
            activeTools[sessionId, default: [:]][callId] = toolName
            // If this tool just started executing, clear any fallback pending-part key for it
            pendingInteractions[sessionId]?.removeValue(forKey: "part:\(callId)")
        }

        guard !seedOnly else { return }
        // Never overwrite an active permission/question prompt with a parallel background tool status
        guard topInteraction(for: sessionId) == nil else { return }

        refreshSessionMetasIfMissing(sessionId)
        let isSub = sessionMetas[sessionId]?.isSubagent ?? false
        emit(
            phase: .working,
            sessionId: sessionId,
            title: resolvedTitle(for: sessionId),
            detail: currentWorkingDetail(for: sessionId),
            isSubagent: isSub,
            isProgressUpdate: true
        )
    }

    private func handleToolFinished(sessionId: String, callId: String, seedOnly: Bool) {
        if !callId.isEmpty {
            activeTools[sessionId]?.removeValue(forKey: callId)
            pendingInteractions[sessionId]?.removeValue(forKey: "tool:\(callId)")
            pendingInteractions[sessionId]?.removeValue(forKey: "part:\(callId)")
        }
        guard !seedOnly else { return }
        guard activeTurns[sessionId] != nil else { return }
        emitPostInteractionWorkingOrPending(sessionId: sessionId)
    }

    private func handleInteractionOpened(
        sessionId: String,
        key: String,
        phase: TaskPhase,
        detail: String,
        eventId: String,
        seedOnly: Bool
    ) {
        clearCompleted(sessionId)
        if activeTurns[sessionId] == nil {
            activeTurns[sessionId] = "active"
        }
        pendingInteractions[sessionId, default: [:]][key] = PendingInteraction(
            phase: phase,
            detail: detail,
            eventId: eventId
        )
        guard !seedOnly else { return }

        refreshSessionMetasIfMissing(sessionId)
        let isSub = sessionMetas[sessionId]?.isSubagent ?? false
        emit(
            phase: phase,
            sessionId: sessionId,
            title: resolvedTitle(for: sessionId),
            detail: detail,
            eventId: eventId,
            isSubagent: isSub
        )
    }

    private func handlePermissionResolved(sessionId: String, requestId: String, seedOnly: Bool) {
        if var map = pendingInteractions[sessionId] {
            if !requestId.isEmpty, map.removeValue(forKey: requestId) != nil {
                // Also remove any CLI fallback `part:*` approval key
                map = map.filter { !($0.key.hasPrefix("part:") && $0.value.phase == .needsApproval) }
            } else {
                // `tool.permission.resolved` may not always mirror the mobile-push key: clear open approvals on this session
                map = map.filter { $0.value.phase != .needsApproval }
            }
            pendingInteractions[sessionId] = map.isEmpty ? nil : map
        }
        guard !seedOnly else { return }
        guard activeTurns[sessionId] != nil else { return }
        emitPostInteractionWorkingOrPending(sessionId: sessionId)
    }

    private func resolveInteraction(sessionId: String, key: String, seedOnly: Bool) {
        if var map = pendingInteractions[sessionId] {
            map.removeValue(forKey: key)
            pendingInteractions[sessionId] = map.isEmpty ? nil : map
        }
        guard !seedOnly else { return }
        guard activeTurns[sessionId] != nil else { return }
        emitPostInteractionWorkingOrPending(sessionId: sessionId)
    }

    private func emitPostInteractionWorkingOrPending(sessionId: String) {
        let isSub = sessionMetas[sessionId]?.isSubagent ?? false
        let title = resolvedTitle(for: sessionId)
        if let nextPending = topInteraction(for: sessionId) {
            emit(
                phase: nextPending.phase,
                sessionId: sessionId,
                title: title,
                detail: nextPending.detail,
                eventId: nextPending.eventId,
                isSubagent: isSub
            )
        } else {
            emit(
                phase: .working,
                sessionId: sessionId,
                title: title,
                detail: currentWorkingDetail(for: sessionId),
                isSubagent: isSub
            )
        }
    }

    private func handleTurnFinished(sessionId: String, turnId: String, failed: Bool, cancelled: Bool, seedOnly: Bool) {
        activeTurns.removeValue(forKey: sessionId)
        activeTools.removeValue(forKey: sessionId)
        pendingInteractions.removeValue(forKey: sessionId)

        guard !seedOnly else { return }

        refreshSessionMetas()
        let isSub = sessionMetas[sessionId]?.isSubagent ?? false
        let title = resolvedTitle(for: sessionId)

        if cancelled {
            emit(
                phase: .idle,
                sessionId: sessionId,
                title: title,
                detail: "",
                isSubagent: isSub
            )
            return
        }

        guard !wasRecentlyCompleted(sessionId, within: 6.0) else { return }
        markCompleted(sessionId)

        let eidSuffix = turnId.isEmpty ? "\(Int(Date().timeIntervalSince1970))" : turnId
        if failed {
            emit(
                phase: .error,
                sessionId: sessionId,
                title: title,
                detail: "ZCode 任务执行出错，请切回查看",
                eventId: "zcode-err-\(sessionId)-\(eidSuffix)",
                isSubagent: isSub
            )
        } else {
            emit(
                phase: .completed,
                sessionId: sessionId,
                title: title,
                detail: "本轮任务已完成，点击切回 ZCode",
                eventId: "zcode-done-\(sessionId)-\(eidSuffix)",
                isSubagent: isSub
            )
        }
    }

    // MARK: - 3) SQLite Live Pending Tool Part Inspection (Enriches Approval Tool Name + Standalone CLI Fallback)

    private func pollPendingPartsForActiveTurns() {
        guard !activeTurns.isEmpty, let db = openReadOnly(cliDBPath) else { return }
        defer { sqlite3_close(db) }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        for sid in Array(activeTurns.keys) {
            let pendingTools = queryPendingToolParts(db: db, sessionId: sid)
            let pendingCallIds = Set(pendingTools.map { $0.callId })

            // Clean up any `part:*` interaction whose tool part is no longer `"pending"`
            if var map = pendingInteractions[sid] {
                var removed = false
                for k in Array(map.keys) where k.hasPrefix("part:") {
                    let cid = String(k.dropFirst(5))
                    if !pendingCallIds.contains(cid) {
                        map.removeValue(forKey: k)
                        removed = true
                    }
                }
                if removed {
                    pendingInteractions[sid] = map.isEmpty ? nil : map
                    emitPostInteractionWorkingOrPending(sessionId: sid)
                }
            }

            // If no `[mobile-push]` interaction is currently registered (e.g. standalone `zcode` CLI in terminal)
            // and a tool part has stayed in `"status":"pending"` for >= 850ms, surface it automatically!
            if topInteraction(for: sid) == nil {
                for pt in pendingTools where (nowMs - pt.createdAt) >= 850 && (nowMs - pt.createdAt) <= 1_800_000 {
                    if isInteractiveQuestionTool(pt.toolName) {
                        handleInteractionOpened(
                            sessionId: sid,
                            key: "part:\(pt.callId)",
                            phase: .needsInput,
                            detail: "ZCode 正在等待你的输入或回答",
                            eventId: "zcode-part-q-\(pt.callId)",
                            seedOnly: false
                        )
                    } else {
                        let detail = pt.toolName.isEmpty ? "ZCode 请求你的执行授权" : "请求批准执行工具: \(pt.toolName)"
                        handleInteractionOpened(
                            sessionId: sid,
                            key: "part:\(pt.callId)",
                            phase: .needsApproval,
                            detail: detail,
                            eventId: "zcode-part-appr-\(pt.callId)",
                            seedOnly: false
                        )
                    }
                    break
                }
            }
        }
    }

    private func approvalDetail(for sessionId: String) -> String {
        if let db = openReadOnly(cliDBPath) {
            defer { sqlite3_close(db) }
            if let first = queryPendingToolParts(db: db, sessionId: sessionId).first, !first.toolName.isEmpty {
                return "请求批准执行工具: \(first.toolName)"
            }
        }
        return "ZCode 请求你的执行授权"
    }

    private func queryPendingToolParts(db: OpaquePointer, sessionId: String) -> [(callId: String, toolName: String, createdAt: Int64)] {
        let strippedId = sessionId.hasPrefix("sess_") ? String(sessionId.dropFirst(5)) : sessionId
        let sql = """
        SELECT time_created, data
        FROM part
        WHERE (session_id = ? OR session_id = ?)
        ORDER BY time_created DESC
        LIMIT 8
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
        sqlite3_bind_text(stmt, 2, (strippedId as NSString).utf8String, -1, nil)

        var result: [(String, String, Int64)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let created = sqlite3_column_int64(stmt, 0)
            let raw = colText(stmt, 1)
            guard raw.contains("\"type\":\"tool\"") && raw.contains("\"pending\""),
                  let d = raw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  (obj["type"] as? String) == "tool",
                  let state = obj["state"] as? [String: Any],
                  (state["status"] as? String) == "pending" else {
                continue
            }
            let callId = (obj["callID"] as? String) ?? ""
            let tool = (obj["tool"] as? String) ?? ""
            if !callId.isEmpty {
                result.append((callId, tool, created))
            }
        }
        return result
    }

    // MARK: - 4) SQLite Metadata & Post-Turn Safety-Net (`cli/db/db.sqlite` & `v2/tasks-index.sqlite`)

    private func refreshSessionMetasIfMissing(_ sessionId: String) {
        if let t = sessionMetas[sessionId]?.title, !t.isEmpty { return }
        refreshSessionMetas()
    }

    private func refreshSessionMetas() {
        if let db = openReadOnly(cliDBPath) {
            defer { sqlite3_close(db) }
            let sql = "SELECT id, COALESCE(title, ''), COALESCE(parent_id, '') FROM session ORDER BY time_updated DESC LIMIT 50"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = normalizeSessionId(colText(stmt, 0))
                    let ti = colText(stmt, 1).truncated(40)
                    let parentId = colText(stmt, 2)
                    guard !id.isEmpty else { continue }
                    let prevTitle = sessionMetas[id]?.title ?? ""
                    sessionMetas[id] = SessionMeta(
                        title: ti.isEmpty ? prevTitle : ti,
                        isSubagent: !parentId.isEmpty
                    )
                }
            }
        }
    }

    private func pollCLIDatabase() {
        guard let db = openReadOnly(cliDBPath) else { return }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT session_id, turn_id, COALESCE(status, ''), COALESCE(completed_at, 0), COALESCE(cancelled_by_user, 0)
        FROM turn_usage
        ORDER BY started_at DESC
        LIMIT 20
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else { return }
        defer { sqlite3_finalize(stmt) }

        var rows: [(sid: String, tid: String, status: String, comp: Int64, cancelled: Int)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let sid = normalizeSessionId(colText(stmt, 0))
            let tid = colText(stmt, 1)
            let st = colText(stmt, 2).lowercased()
            let comp = sqlite3_column_int64(stmt, 3)
            let canc = Int(sqlite3_column_int(stmt, 4))
            if !sid.isEmpty && !tid.isEmpty {
                rows.append((sid, tid, st, comp, canc))
            }
        }

        for r in rows.reversed() {
            let key = "\(r.sid):\(r.tid)"
            let prev = turnSnaps[key]
            turnSnaps[key] = TurnSnap(status: r.status, completedAt: r.comp)
            guard prev?.status != r.status else { continue }

            if r.status == "completed" {
                handleTurnFinished(sessionId: r.sid, turnId: r.tid, failed: false, cancelled: r.cancelled != 0, seedOnly: false)
            } else if r.status == "failed" || r.status == "error" {
                handleTurnFinished(sessionId: r.sid, turnId: r.tid, failed: true, cancelled: false, seedOnly: false)
            } else if r.status == "cancelled" {
                handleTurnFinished(sessionId: r.sid, turnId: r.tid, failed: false, cancelled: true, seedOnly: false)
            }
        }
    }

    private func pollTasksIndexDatabase() {
        guard let db = openReadOnly(tasksDBPath) else { return }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT task_id,
               COALESCE(NULLIF(title, ''), NULLIF(cli_title, ''), ''),
               COALESCE(task_status, ''),
               COALESCE(cli_last_outcome, ''),
               COALESCE(unread_at, 0),
               MAX(COALESCE(updated_at, 0), COALESCE(cli_updated_at, 0))
        FROM tasks
        WHERE COALESCE(deleted, 0) = 0 AND COALESCE(cli_deleted, 0) = 0
        ORDER BY 6 DESC
        LIMIT 30
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else { return }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = normalizeSessionId(colText(stmt, 0))
            let rawTitle = colText(stmt, 1).truncated(40)
            let status = colText(stmt, 2).lowercased()
            let outcome = colText(stmt, 3).lowercased()
            let unreadAt = sqlite3_column_int64(stmt, 4)
            let updatedAt = sqlite3_column_int64(stmt, 5)
            guard !id.isEmpty else { continue }

            let prev = taskSnaps[id]
            taskSnaps[id] = TaskSnap(status: status, outcome: outcome, unreadAt: unreadAt, updatedAt: updatedAt, title: rawTitle)

            if !rawTitle.isEmpty {
                let prevTitle = sessionMetas[id]?.title ?? ""
                let isSub = sessionMetas[id]?.isSubagent ?? false
                sessionMetas[id] = SessionMeta(title: rawTitle, isSubagent: isSub)
                if prevTitle != rawTitle {
                    PetStore.shared.updateSessionTitle(harness: .glm, sessionId: id, title: rawTitle)
                }
            }

            // Safety-net completion/error if tasks-index transitions while activeTurns still held the session
            let statusChanged = (prev != nil && prev?.status != status && !status.isEmpty)
            if statusChanged && activeTurns[id] != nil {
                if status == "completed" || status == "completedsuccess" {
                    handleTurnFinished(sessionId: id, turnId: "\(updatedAt)", failed: false, cancelled: false, seedOnly: false)
                } else if status == "failed" || status == "error" {
                    handleTurnFinished(sessionId: id, turnId: "\(updatedAt)", failed: true, cancelled: false, seedOnly: false)
                } else if status == "interrupted" || status == "cancelled" || status == "completedinterrupted" {
                    handleTurnFinished(sessionId: id, turnId: "\(updatedAt)", failed: false, cancelled: true, seedOnly: false)
                }
            }
        }
    }

    // MARK: - File Tailing & Helpers

    private func latestLogFile(in dir: URL, prefix: String, suffix: String) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        let matched = names.filter { name in
            (prefix.isEmpty || name.hasPrefix(prefix)) && (suffix.isEmpty || name.hasSuffix(suffix))
        }.sorted()
        guard let last = matched.last else { return nil }
        return dir.appendingPathComponent(last).path
    }

    private func fileSize(_ path: String) -> UInt64 {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64) ?? 0
    }

    private func readNewLines(cursor: inout TailCursor, targetPath: String, dropFirstLine: Bool = false) -> [String] {
        if cursor.path != targetPath {
            // Rotated to a new day's log file: read from offset 0 so zero midnight events are missed!
            cursor = TailCursor(path: targetPath, offset: 0, remainder: Data())
        }
        let currentSize = fileSize(targetPath)
        if currentSize < cursor.offset {
            cursor.offset = 0
            cursor.remainder.removeAll()
        }
        guard currentSize > cursor.offset,
              let fh = FileHandle(forReadingAtPath: targetPath) else {
            return []
        }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: cursor.offset)
            guard let chunk = try fh.readToEnd(), !chunk.isEmpty else { return [] }
            cursor.offset += UInt64(chunk.count)

            var combined = cursor.remainder
            combined.append(chunk)

            var lines: [String] = []
            var start = 0
            let newline = UInt8(ascii: "\n")
            combined.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                let count = rawBuf.count
                for i in 0..<count where base[i] == newline {
                    let slice = Data(bytes: base + start, count: i - start)
                    if let str = String(data: slice, encoding: .utf8) {
                        lines.append(str.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    start = i + 1
                }
            }
            if start < combined.count {
                cursor.remainder = combined.subdata(in: start..<combined.count)
            } else {
                cursor.remainder.removeAll(keepingCapacity: true)
            }
            if dropFirstLine && !lines.isEmpty {
                lines.removeFirst()
            }
            return lines.filter { !$0.isEmpty }
        } catch {
            return []
        }
    }

    private func extractTrailingJSONObject(from line: String) -> [String: Any]? {
        guard let openBrace = line.firstIndex(of: "{"),
              let closeBrace = line.lastIndex(of: "}"),
              openBrace < closeBrace else {
            return nil
        }
        let sub = String(line[openBrace...closeBrace])
        guard let data = sub.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private func normalizeSessionId(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("sess_") { return trimmed }
        if UUID(uuidString: trimmed) != nil { return "sess_\(trimmed.lowercased())" }
        return trimmed
    }

    private func stripStateSuffix(from eventId: String) -> String {
        if eventId.hasSuffix(":open") {
            return String(eventId.dropLast(5))
        }
        if eventId.hasSuffix(":resolved") {
            return String(eventId.dropLast(9))
        }
        return eventId
    }

    private func recordSeenMobilePushId(_ id: String) -> Bool {
        if seenMobilePushIds.contains(id) { return false }
        seenMobilePushIds.insert(id)
        seenMobilePushOrder.append(id)
        if seenMobilePushOrder.count > 400 {
            let drop = 150
            for old in seenMobilePushOrder.prefix(drop) {
                seenMobilePushIds.remove(old)
            }
            seenMobilePushOrder.removeFirst(drop)
        }
        return true
    }

    private func isInteractiveQuestionTool(_ name: String) -> Bool {
        let low = name.lowercased()
        return low == "askuserquestion"
            || low == "ask_user_question"
            || low == "userinput"
            || low == "user_input"
            || low.contains("askuser")
    }

    private func topInteraction(for sessionId: String) -> PendingInteraction? {
        guard let map = pendingInteractions[sessionId], !map.isEmpty else { return nil }
        return map.values.max { $0.phase.priority < $1.phase.priority }
    }

    private func currentWorkingDetail(for sessionId: String) -> String {
        if let tools = activeTools[sessionId], let activeName = tools.values.first(where: { !$0.isEmpty }) {
            return "正在调用工具: \(activeName)"
        }
        return "ZCode / GLM 正在思考与执行中…"
    }

    private func resolvedTitle(for id: String) -> String {
        if let t = sessionMetas[id]?.title, !t.isEmpty { return t }
        if let t = taskSnaps[id]?.title, !t.isEmpty { return t.truncated(40) }
        return "ZCode / GLM 会话"
    }

    private func markCompleted(_ id: String) {
        recentCompletedAt[id] = Date()
        if recentCompletedAt.count > 40 {
            let now = Date()
            recentCompletedAt = recentCompletedAt.filter { now.timeIntervalSince($0.value) <= 60 }
        }
    }

    private func clearCompleted(_ id: String) {
        recentCompletedAt.removeValue(forKey: id)
    }

    private func wasRecentlyCompleted(_ id: String, within seconds: TimeInterval) -> Bool {
        guard let t = recentCompletedAt[id] else { return false }
        return Date().timeIntervalSince(t) < seconds
    }

    private func openReadOnly(_ path: String) -> OpaquePointer? {
        SQLiteReadOnly.open(path: path, busyTimeoutMs: 250)
    }

    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cstr)
    }
}
