import Foundation
import SQLite3

/// Monitors Antigravity (Gemini) directly via:
/// 1) ~/.gemini/antigravity/conversation_summaries.db (live status, step_count, title, parent_conversation_id)
/// 2) Per-conversation system transcript logs (`transcript.jsonl`: pending ask_question / RequestFeedback / active tool step / error)
/// Works seamlessly even for sessions started before hooks were installed, and deduplicates cleanly with EventFileMonitor hooks.
final class AntigravityMonitor {
    private struct ConvSnap {
        var status: String
        var notFullyIdle: Int
        var stepCount: Int
        var title: String
        var isSubagent: Bool
        var projectId: String?
        var lastTranscriptSize: UInt64 = 0
        var lastPendingPromptKey: String = ""
    }

    private let queue = DispatchQueue(label: "com.agy.harnesspet.antigravity")
    private let dbPath: String
    private let brainDir: URL
    private var timer: DispatchSourceTimer?
    private var snaps: [String: ConvSnap] = [:]
    private var initialized = false

    init() {
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity", isDirectory: true)
        self.dbPath = base.appendingPathComponent("conversation_summaries.db").path
        self.brainDir = base.appendingPathComponent("brain", isDirectory: true)
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 1.0, leeway: .milliseconds(200))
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
        guard FileManager.default.fileExists(atPath: dbPath),
              let db = SQLiteReadOnly.open(path: dbPath, busyTimeoutMs: 300) else {
            return
        }
        defer { sqlite3_close(db) }

        // Prioritize top-level conversations (`parent_conversation_id = ''`) so 25+ Swarm subagents
        // can NEVER push a running or completing user conversation out of the query window!
        let sqlWithProject = """
        SELECT conversation_id, title, status, not_fully_idle, step_count, parent_conversation_id, project_id
        FROM conversation_summaries
        ORDER BY (CASE WHEN COALESCE(parent_conversation_id, '') = '' THEN 0 ELSE 1 END) ASC,
                 last_modified_time DESC
        LIMIT 35
        """
        let sqlFallback = """
        SELECT conversation_id, title, status, not_fully_idle, step_count, parent_conversation_id
        FROM conversation_summaries
        ORDER BY (CASE WHEN COALESCE(parent_conversation_id, '') = '' THEN 0 ELSE 1 END) ASC,
                 last_modified_time DESC
        LIMIT 35
        """

        var rawStmt: OpaquePointer?
        var hasProjectCol = true
        if sqlite3_prepare_v2(db, sqlWithProject, -1, &rawStmt, nil) != SQLITE_OK || rawStmt == nil {
            if let rawStmt = rawStmt { sqlite3_finalize(rawStmt) }
            rawStmt = nil
            hasProjectCol = false
            guard sqlite3_prepare_v2(db, sqlFallback, -1, &rawStmt, nil) == SQLITE_OK, rawStmt != nil else {
                if let rawStmt = rawStmt { sqlite3_finalize(rawStmt) }
                return
            }
        }
        guard let stmt = rawStmt else { return }
        defer { sqlite3_finalize(stmt) }

        var latestRows: [(id: String, title: String, status: String, nfi: Int, steps: Int, isSub: Bool, projectId: String?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let cid = colText(stmt, 0)
            let title = colText(stmt, 1)
            let status = colText(stmt, 2)
            let nfi = Int(sqlite3_column_int(stmt, 3))
            let steps = Int(sqlite3_column_int(stmt, 4))
            let parentId = colText(stmt, 5)
            let rawProj = hasProjectCol ? colText(stmt, 6).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let projectId: String? = rawProj.isEmpty ? nil : rawProj
            guard !cid.isEmpty else { continue }
            latestRows.append((cid, title, status, nfi, steps, !parentId.isEmpty, projectId))
        }

        if !initialized {
            for r in latestRows {
                var s = ConvSnap(
                    status: r.status,
                    notFullyIdle: r.nfi,
                    stepCount: r.steps,
                    title: r.title,
                    isSubagent: r.isSub,
                    projectId: r.projectId
                )
                if let size = transcriptFileSize(cid: r.id) {
                    s.lastTranscriptSize = size
                }
                snaps[r.id] = s
            }
            initialized = true
            // Seed all currently running top-level sessions so multi-session menu & navigation work immediately
            for running in latestRows where !running.isSub && isRunningStatus(running.status) {
                emit(
                    phase: .working,
                    sessionId: running.id,
                    title: running.title.isEmpty ? "Antigravity 会话" : running.title,
                    detail: "正在执行中（第 \(running.steps) 步）",
                    projectId: running.projectId,
                    isSubagent: false,
                    silent: true
                )
            }
            return
        }

        for r in latestRows {
            let prev = snaps[r.id]
            let displayTitle = r.title.isEmpty ? (prev?.title.isEmpty == false ? prev!.title : "Antigravity 会话") : r.title

            let wasRunning = prev.map { isRunningStatus($0.status) } ?? false
            let nowRunning = isRunningStatus(r.status)
            let nowWaitingStatus = isWaitingStatus(r.status)
            let nowIdle = r.status.uppercased().contains("IDLE")

            var updatedSnap = prev ?? ConvSnap(
                status: r.status,
                notFullyIdle: r.nfi,
                stepCount: r.steps,
                title: r.title,
                isSubagent: r.isSub,
                projectId: r.projectId
            )
            updatedSnap.status = r.status
            updatedSnap.notFullyIdle = r.nfi
            updatedSnap.stepCount = r.steps
            if !r.title.isEmpty {
                if prev?.title != r.title && !r.isSub {
                    PetStore.shared.updateSessionTitle(harness: .antigravity, sessionId: r.id, title: r.title)
                }
                updatedSnap.title = r.title
            }
            if let pid = r.projectId, !pid.isEmpty {
                updatedSnap.projectId = pid
            }
            updatedSnap.isSubagent = r.isSub

            // 1) Explicit waiting status from DB
            if nowWaitingStatus && prev?.status != r.status {
                emit(
                    phase: .needsInput,
                    sessionId: r.id,
                    title: displayTitle,
                    detail: "Antigravity 正在等待你的输入或确认",
                    eventId: "agy-wait-db-\(r.id)-\(r.steps)",
                    projectId: updatedSnap.projectId,
                    isSubagent: r.isSub
                )
            }

            // 2) Transition RUNNING -> IDLE (task finished or errored)
            if wasRunning && nowIdle {
                let tailInfo = inspectTranscriptTail(cid: r.id)
                if tailInfo.hasPendingQuestion {
                    emit(
                        phase: .needsInput,
                        sessionId: r.id,
                        title: displayTitle,
                        detail: tailInfo.promptSummary.isEmpty ? "正在等待你回答问题" : tailInfo.promptSummary,
                        eventId: "agy-q-\(r.id)-\(tailInfo.stepIndex)",
                        projectId: updatedSnap.projectId,
                        isSubagent: r.isSub
                    )
                } else if tailInfo.endedWithError {
                    emit(
                        phase: .error,
                        sessionId: r.id,
                        title: displayTitle,
                        detail: tailInfo.errorSummary.isEmpty ? "执行过程中发生错误，请查看详情" : tailInfo.errorSummary,
                        eventId: "agy-err-\(r.id)-\(r.steps)",
                        projectId: updatedSnap.projectId,
                        isSubagent: r.isSub
                    )
                } else {
                    emit(
                        phase: .completed,
                        sessionId: r.id,
                        title: displayTitle,
                        detail: "本轮任务已完成（共 \(r.steps) 步）",
                        eventId: "agy-done-\(r.id)-\(r.steps)",
                        projectId: updatedSnap.projectId,
                        isSubagent: r.isSub
                    )
                }
            } else if nowRunning {
                // 3) Currently running: check transcript for pending ask_question / RequestFeedback or step progress
                let curSize = transcriptFileSize(cid: r.id) ?? 0
                if curSize != updatedSnap.lastTranscriptSize || !wasRunning || (prev?.stepCount ?? -1) != r.steps {
                    updatedSnap.lastTranscriptSize = curSize
                    let tailInfo = inspectTranscriptTail(cid: r.id)
                    if tailInfo.hasPendingQuestion {
                        let key = "q-\(tailInfo.stepIndex)"
                        if updatedSnap.lastPendingPromptKey != key {
                            updatedSnap.lastPendingPromptKey = key
                            emit(
                                phase: .needsInput,
                                sessionId: r.id,
                                title: displayTitle,
                                detail: tailInfo.promptSummary.isEmpty ? "Antigravity 向你发起了提问，等你回复" : tailInfo.promptSummary,
                                eventId: "agy-q-\(r.id)-\(tailInfo.stepIndex)",
                                projectId: updatedSnap.projectId,
                                isSubagent: r.isSub
                            )
                        }
                    } else if tailInfo.hasPendingFeedback {
                        let key = "fb-\(tailInfo.stepIndex)"
                        if updatedSnap.lastPendingPromptKey != key {
                            updatedSnap.lastPendingPromptKey = key
                            emit(
                                phase: .needsApproval,
                                sessionId: r.id,
                                title: displayTitle,
                                detail: tailInfo.promptSummary.isEmpty ? "方案/文档已生成，等待你确认继续" : tailInfo.promptSummary,
                                eventId: "agy-fb-\(r.id)-\(tailInfo.stepIndex)",
                                projectId: updatedSnap.projectId,
                                isSubagent: r.isSub
                            )
                        }
                    } else {
                        updatedSnap.lastPendingPromptKey = ""
                        let progressDetail: String
                        if !tailInfo.activeToolName.isEmpty {
                            progressDetail = "正在执行: \(friendlyToolName(tailInfo.activeToolName))（第 \(r.steps) 步）"
                        } else {
                            progressDetail = "思考与执行中（第 \(r.steps) 步）"
                        }
                        emit(
                            phase: .working,
                            sessionId: r.id,
                            title: displayTitle,
                            detail: progressDetail,
                            projectId: updatedSnap.projectId,
                            isSubagent: r.isSub,
                            isProgressUpdate: wasRunning
                        )
                    }
                }
            }

            snaps[r.id] = updatedSnap
        }

        // Relax any individual Antigravity session that is no longer RUNNING in DB back to .idle
        // (allowing a 4s grace window for newly hook-started `PreInvocation` turns before SQLite flushes `RUNNING`)
        let runningIds = Set(
            latestRows
                .filter { !$0.isSub && (isRunningStatus($0.status) || isWaitingStatus($0.status) || $0.nfi != 0) }
                .map { $0.id }
        )
        let snapProjects = snaps.reduce(into: [String: String]()) { acc, pair in
            if let pid = pair.value.projectId { acc[pair.key] = pid }
        }
        DispatchQueue.main.async { [weak self] in
            let now = Date()
            for (_, st) in PetStore.shared.sessions where st.hostHarness == .antigravity && st.phase == .working {
                if !runningIds.contains(st.sessionId) && now.timeIntervalSince(st.updatedAt) > 4.0 {
                    self?.emit(
                        phase: .idle,
                        sessionId: st.sessionId,
                        projectId: snapProjects[st.sessionId],
                        silent: true
                    )
                }
            }
        }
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
        silent: Bool = false
    ) {
        PetStore.shared.ingest(
            harness: .antigravity,
            hostHarness: .antigravity,
            phase: phase,
            sessionId: sessionId,
            title: title,
            detail: detail,
            eventId: eventId,
            projectId: projectId,
            isSubagent: isSubagent,
            isProgressUpdate: isProgressUpdate,
            silent: silent
        )
    }

    private struct TranscriptTailInfo {
        var stepIndex: Int = 0
        var hasPendingQuestion: Bool = false
        var hasPendingFeedback: Bool = false
        var endedWithError: Bool = false
        var promptSummary: String = ""
        var errorSummary: String = ""
        var activeToolName: String = ""
    }

    private func transcriptURL(cid: String) -> URL {
        brainDir
            .appendingPathComponent(cid, isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
    }

    private func transcriptFileSize(cid: String) -> UInt64? {
        let p = transcriptURL(cid: cid).path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: p) else { return nil }
        return attrs[.size] as? UInt64
    }

    private func inspectTranscriptTail(cid: String) -> TranscriptTailInfo {
        var info = TranscriptTailInfo()
        let url = transcriptURL(cid: cid)
        guard let fh = try? FileHandle(forReadingFrom: url) else { return info }
        defer { try? fh.close() }

        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        let readLen: UInt64 = 64 * 1024
        if size > readLen {
            try? fh.seek(toOffset: size - readLen)
        }
        let data = fh.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return info }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if size > readLen && !lines.isEmpty {
            lines.removeFirst() // discard possibly truncated first line
        }

        // Parse last 20 entries
        let recent = lines.suffix(20).compactMap { line -> [String: Any]? in
            guard let d = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
            return obj
        }

        guard let last = recent.last else { return info }
        info.stepIndex = last["step_index"] as? Int ?? 0
        let lastType = (last["type"] as? String) ?? ""
        let lastStatus = (last["status"] as? String) ?? ""
        if lastType == "ERROR_MESSAGE" || lastStatus == "ERROR" {
            info.endedWithError = true
            if let content = last["content"] as? String {
                info.errorSummary = content.truncated(80)
            }
        }

        // Find the most recent PLANNER_RESPONSE and count GENERIC tool results after it
        if let plannerIdx = recent.lastIndex(where: { ($0["type"] as? String) == "PLANNER_RESPONSE" }) {
            let planner = recent[plannerIdx]
            let pStep = planner["step_index"] as? Int ?? info.stepIndex
            let toolCalls = planner["tool_calls"] as? [[String: Any]] ?? []
            let genericAfter = recent[(plannerIdx + 1)...].filter { ($0["type"] as? String) == "GENERIC" }.count

            if toolCalls.count > genericAfter {
                // Pending tool calls that haven't finished yet!
                let pendingCalls = toolCalls.dropFirst(genericAfter)
                for tc in pendingCalls {
                    let name = (tc["name"] as? String) ?? ""
                    let args = tc["args"] as? [String: Any] ?? [:]
                    if name == "ask_question" {
                        info.hasPendingQuestion = true
                        info.stepIndex = pStep
                        info.promptSummary = extractAskQuestionText(args)
                        return info
                    }
                    if (name == "write_file" || name == "edit_file"),
                       let meta = args["ArtifactMetadata"] as? [String: Any],
                       (meta["RequestFeedback"] as? Bool) == true {
                        info.hasPendingFeedback = true
                        info.stepIndex = pStep
                        if let sum = meta["Summary"] as? String, !sum.isEmpty {
                            info.promptSummary = "等待确认：\(sum.truncated(60))"
                        }
                        return info
                    }
                    if info.activeToolName.isEmpty && !name.isEmpty {
                        info.activeToolName = name
                    }
                }
            } else if let lastTool = toolCalls.last, let name = lastTool["name"] as? String {
                info.activeToolName = name
            }
        }

        return info
    }

    private func extractAskQuestionText(_ args: [String: Any]) -> String {
        if let qs = args["questions"] as? [[String: Any]], let first = qs.first,
           let q = first["question"] as? String, !q.isEmpty {
            return "提问：\(q.truncated(68))"
        }
        if let raw = args["questions"] as? String,
           let data = raw.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let first = arr.first,
           let q = first["question"] as? String, !q.isEmpty {
            return "提问：\(q.truncated(68))"
        }
        return "Antigravity 向你发起了提问，等待你的选择"
    }

    private func friendlyToolName(_ name: String) -> String {
        switch name {
        case "run_command": return "终端命令"
        case "read_file": return "读取文件"
        case "write_file": return "写入文件"
        case "edit_file": return "编辑代码"
        case "search_web": return "网页搜索"
        case "invoke_subagent": return "子代理任务"
        case "ask_question": return "等待提问回复"
        case "update_steps", "update_focus": return "更新进度"
        default: return name
        }
    }

    private func isRunningStatus(_ status: String) -> Bool {
        let u = status.uppercased()
        return u.contains("RUNNING") || u.contains("ACTIVE") || u.contains("EXECUT")
    }

    private func isWaitingStatus(_ status: String) -> Bool {
        let u = status.uppercased()
        return u.contains("WAIT") || u.contains("APPROV") || u.contains("PERMISSION") || u.contains("USER_INPUT")
    }

    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cstr)
    }
}
