import Foundation

/// Monitors DeepSeek Harness (DSH) directly via:
/// 1) ~/.dsh/sessions/**/session.v4.jsonl.zstd (real-time ZSTD-decompressed event stream: turn/start, turn/end, tool/call ask_user_question, approval/asked, session/title)
/// 2) ~/.dsh/.dshw-turn.json (fast turn-completion seq counter written by dsh-whale-widget if installed)
final class DSHMonitor {
    private struct FileTrack {
        var mtime: Date
        var size: UInt64
        var lastSeq: Int
        var title: String
        var pendingKind: TaskPhase?
        var pendingCallId: String
        var isGLMModel: Bool = false
    }

    private let queue = DispatchQueue(label: "com.agy.harnesspet.dsh")
    private let dshHome: URL
    private let sessionsDir: URL
    private let turnFileURL: URL
    private var timer: DispatchSourceTimer?
    private var tracks: [String: FileTrack] = [:]
    private var activeSessionIds: Set<String> = []
    private var cachedSessionFiles: [URL] = []
    private var lastDirScanAt: Date = .distantPast
    private var lastCompletedAtBySession: [String: Date] = [:]
    private var lastAnyCompletionAt: Date = .distantPast
    private var lastTurnFileCompletedSessionId: String = ""
    private var lastTurnSeq: Int = -1
    private var initialized = false

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let envHome = ProcessInfo.processInfo.environment["DSH_HOME"]
        self.dshHome = envHome.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".dsh", isDirectory: true)
        self.sessionsDir = dshHome.appendingPathComponent("sessions", isDirectory: true)
        self.turnFileURL = dshHome.appendingPathComponent(".dshw-turn.json")
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.6, repeating: 1.0, leeway: .milliseconds(250))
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
        let now = Date()
        if !initialized || now.timeIntervalSince(lastDirScanAt) >= 4.0 {
            cachedSessionFiles = findRecentSessionFiles(limit: 8)
            lastDirScanAt = now
        }
        let zstdFiles = cachedSessionFiles

        if !initialized {
            for f in zstdFiles {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
                   let mtime = attrs[.modificationDate] as? Date,
                   let size = attrs[.size] as? UInt64 {
                    // Record current mtime/size without decoding old history on startup
                    tracks[f.path] = FileTrack(mtime: mtime, size: size, lastSeq: -1, title: "", pendingKind: nil, pendingCallId: "")
                }
            }
            lastTurnSeq = readTurnFileSeq() ?? -1
            initialized = true
            return
        }

        var zstdTriggeredCompletion = false

        for f in zstdFiles {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let size = attrs[.size] as? UInt64 else { continue }

            let prev = tracks[f.path]
            if let prev = prev, prev.mtime == mtime && prev.size == size {
                continue
            }

            guard let raw = try? Data(contentsOf: f), !raw.isEmpty,
                  let decompressed = ZstdDecoder.shared.decompress(raw),
                  let text = String(data: decompressed, encoding: .utf8) else {
                continue
            }

            let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            var track = prev ?? FileTrack(mtime: mtime, size: size, lastSeq: -1, title: "", pendingKind: nil, pendingCallId: "")
            let isFirstDecodeOfExistingFile = (track.lastSeq < 0 && prev != nil)

            var latestTitle = track.title
            var maxSeq = track.lastSeq
            var newEvents: [[String: Any]] = []

            // Extract latest session title from whole file if not yet known
            if latestTitle.isEmpty {
                latestTitle = extractSessionTitle(from: lines)
            }

            if isFirstDecodeOfExistingFile {
                // First modification of a pre-existing `.zstd` file after launch:
                // Scan the recent tail without letting trailing delivery-ack (`session-log-deepseek/delivery-accepted`)
                // or `session/title-llm-request` lines swallow `turn/start` or `turn/end`!
                var tailObjs: [[String: Any]] = []
                for line in lines.suffix(60) {
                    guard let d = line.data(using: .utf8),
                          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                    let seq = o["seq"] as? Int ?? 0
                    if seq > maxSeq { maxSeq = seq }
                    if let type = o["type"] as? String, type == "session/title",
                       let data = o["data"] as? [String: Any],
                       let ti = data["title"] as? String, !ti.isEmpty {
                        latestTitle = ti
                    }
                    tailObjs.append(o)
                }

                let lastStartIdx = tailObjs.lastIndex { ($0["type"] as? String) == "turn/start" }
                let lastEndIdx = tailObjs.lastIndex {
                    let t = ($0["type"] as? String) ?? ""
                    return t == "turn/end" || t == "turn/error" || t == "turn/failed" || t == "turn/aborted" || t == "turn/cancelled" || t == "turn/canceled"
                }

                if let endIdx = lastEndIdx, (lastStartIdx == nil || endIdx > lastStartIdx!) {
                    // Most recent turn already finished: replay model context from that turn (if present) + the terminal event
                    if let startIdx = lastStartIdx {
                        newEvents = tailObjs[startIdx...endIdx].filter {
                            let t = ($0["type"] as? String) ?? ""
                            return t == "request/header" || t == "request/context" || $0["seq"] as? Int == tailObjs[endIdx]["seq"] as? Int
                        }
                    } else {
                        newEvents = [tailObjs[endIdx]]
                    }
                } else if let startIdx = lastStartIdx {
                    // A turn is currently in flight: replay from `turn/start` onward
                    newEvents = Array(tailObjs[startIdx...])
                } else if let lastLifecycle = tailObjs.last(where: { Self.isLifecycleEvent(($0["type"] as? String) ?? "") }) {
                    newEvents = [lastLifecycle]
                }
            } else {
                // Lossless reverse-seq scan: iterate backward from EOF until `seq <= track.lastSeq`,
                // so fast bursts (>80 streaming delta / delivery-accepted lines per second) NEVER drop `turn/end`!
                var reversedNew: [[String: Any]] = []
                let prevLastSeq = track.lastSeq
                for line in lines.reversed() {
                    guard let d = line.data(using: .utf8),
                          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                    let seq = o["seq"] as? Int ?? 0
                    if prevLastSeq >= 0 && seq <= prevLastSeq {
                        break
                    }
                    if seq > maxSeq { maxSeq = seq }
                    reversedNew.append(o)
                }
                newEvents = reversedNew.reversed()
                for o in newEvents {
                    if let type = o["type"] as? String, type == "session/title",
                       let data = o["data"] as? [String: Any],
                       let ti = data["title"] as? String, !ti.isEmpty {
                        latestTitle = ti
                    }
                }
            }

            let sessionId = f.deletingLastPathComponent().lastPathComponent
            let displayTitle = latestTitle.isEmpty ? "DeepSeek 会话" : latestTitle
            if !latestTitle.isEmpty && latestTitle != track.title {
                let targetHarness: HarnessKind = track.isGLMModel ? .glm : .dsh
                PetStore.shared.updateSessionTitle(harness: targetHarness, sessionId: sessionId, title: latestTitle)
            }

            for ev in newEvents {
                let type = (ev["type"] as? String) ?? ""
                let seq = ev["seq"] as? Int ?? maxSeq
                let data = (ev["data"] as? [String: Any]) ?? [:]
                let headerConfigModel = (((data["header"] as? [String: Any])?["config"] as? [String: Any])?["model"] as? String) ?? ""
                let rawModel = ((data["model"] as? String) ?? (data["modelId"] as? String) ?? (ev["model"] as? String) ?? headerConfigModel).lowercased()
                if rawModel.contains("glm") || rawModel.contains("zhipu") || rawModel.contains("bigmodel") || rawModel.contains("z.ai") {
                    track.isGLMModel = true
                } else if rawModel.contains("deepseek") {
                    track.isGLMModel = false
                }
                let targetHarness: HarnessKind = track.isGLMModel ? .glm : .dsh
                let actorName = track.isGLMModel ? "GLM" : "DeepSeek"

                switch type {
                case "turn/start":
                    track.pendingKind = nil
                    track.pendingCallId = ""
                    activeSessionIds.insert(sessionId)
                    clearRecentCompletion(for: sessionId)
                    emit(
                        harness: targetHarness,
                        phase: .working,
                        sessionId: sessionId,
                        title: displayTitle,
                        detail: "\(actorName) 开始新一轮思考与执行…"
                    )

                case "tool/call":
                    activeSessionIds.insert(sessionId)
                    clearRecentCompletion(for: sessionId)
                    let toolName = (data["name"] as? String) ?? (data["toolName"] as? String) ?? ""
                    if toolName == "ask_user_question" {
                        let cid = extractCallId(data)
                        track.pendingKind = .needsInput
                        track.pendingCallId = cid
                        let qText = extractDshQuestion(data)
                        emit(
                            harness: targetHarness,
                            phase: .needsInput,
                            sessionId: sessionId,
                            title: displayTitle,
                            detail: qText.isEmpty ? "\(actorName) 正在向你提问，等你回答" : "提问：\(qText)",
                            eventId: "dsh-ask-\(sessionId)-\(seq)"
                        )
                    } else if !toolName.isEmpty {
                        emit(
                            harness: targetHarness,
                            phase: .working,
                            sessionId: sessionId,
                            title: displayTitle,
                            detail: "正在调用工具: \(toolName)",
                            isProgressUpdate: true
                        )
                    }

                case "approval/asked":
                    activeSessionIds.insert(sessionId)
                    clearRecentCompletion(for: sessionId)
                    let aid = (data["id"] as? String) ?? "a\(seq)"
                    track.pendingKind = .needsApproval
                    track.pendingCallId = aid
                    let desc = (data["command"] as? String) ?? (data["tool"] as? String) ?? (data["summary"] as? String) ?? ""
                    emit(
                        harness: targetHarness,
                        phase: .needsApproval,
                        sessionId: sessionId,
                        title: displayTitle,
                        detail: desc.isEmpty ? "\(actorName) 请求你的授权批准" : "请求授权：\(desc.truncated(60))",
                        eventId: "dsh-appr-\(sessionId)-\(aid)"
                    )

                case "tool/result":
                    if track.pendingKind == .needsInput {
                        track.pendingKind = nil
                        track.pendingCallId = ""
                        emit(
                            harness: targetHarness,
                            phase: .working,
                            sessionId: sessionId,
                            title: displayTitle,
                            detail: "已收到你的回复，继续执行中…"
                        )
                    }

                case let t where t.hasPrefix("approval/") && t != "approval/asked":
                    if track.pendingKind == .needsApproval {
                        track.pendingKind = nil
                        track.pendingCallId = ""
                        emit(
                            harness: targetHarness,
                            phase: .working,
                            sessionId: sessionId,
                            title: displayTitle,
                            detail: "授权已处理，继续执行中…"
                        )
                    }

                case "turn/aborted", "turn/cancelled", "turn/canceled":
                    track.pendingKind = nil
                    track.pendingCallId = ""
                    activeSessionIds.remove(sessionId)
                    emit(
                        harness: targetHarness,
                        phase: .idle,
                        sessionId: sessionId,
                        title: displayTitle,
                        detail: "",
                        silent: true
                    )

                case "turn/error", "turn/failed":
                    track.pendingKind = nil
                    track.pendingCallId = ""
                    activeSessionIds.remove(sessionId)
                    zstdTriggeredCompletion = true
                    markSessionCompleted(sessionId)
                    let aliasPlaceholder = lastTurnFileCompletedSessionId.hasPrefix("dsh-turn-") ? [lastTurnFileCompletedSessionId] : []
                    emit(
                        harness: targetHarness,
                        phase: .error,
                        sessionId: sessionId,
                        title: displayTitle,
                        detail: "本轮任务异常结束，请切回查看",
                        eventId: "dsh-err-\(sessionId)-\(seq)",
                        replacesSessionIds: aliasPlaceholder
                    )

                case "turn/end":
                    track.pendingKind = nil
                    track.pendingCallId = ""
                    activeSessionIds.remove(sessionId)
                    zstdTriggeredCompletion = true
                    let reasonObj = data["reason"] as? [String: Any]
                    let kind = (reasonObj?["kind"] as? String) ?? "completed"
                    let aliasPlaceholder = lastTurnFileCompletedSessionId.hasPrefix("dsh-turn-") ? [lastTurnFileCompletedSessionId] : []
                    if kind == "error" || kind == "failed" {
                        markSessionCompleted(sessionId)
                        emit(
                            harness: targetHarness,
                            phase: .error,
                            sessionId: sessionId,
                            title: displayTitle,
                            detail: "本轮任务异常结束，请切回查看",
                            eventId: "dsh-end-\(sessionId)-\(seq)",
                            replacesSessionIds: aliasPlaceholder
                        )
                    } else if kind == "aborted" || kind == "canceled" || kind == "cancelled" {
                        emit(
                            harness: targetHarness,
                            phase: .idle,
                            sessionId: sessionId,
                            title: displayTitle,
                            detail: "",
                            replacesSessionIds: aliasPlaceholder,
                            silent: true
                        )
                    } else {
                        let suppressedByPlaceholder = lastTurnFileCompletedSessionId.hasPrefix("dsh-turn-")
                            && Date().timeIntervalSince(lastAnyCompletionAt) < 5.0
                        if !wasSessionRecentlyCompleted(sessionId, within: 5.0) {
                            markSessionCompleted(sessionId)
                            emit(
                                harness: targetHarness,
                                phase: .completed,
                                sessionId: sessionId,
                                title: displayTitle,
                                detail: "本轮任务已完成，点击切回 \(actorName)",
                                eventId: suppressedByPlaceholder ? nil : "dsh-end-\(sessionId)-\(seq)",
                                replacesSessionIds: aliasPlaceholder,
                                silent: suppressedByPlaceholder
                            )
                        } else if !latestTitle.isEmpty {
                            PetStore.shared.updateSessionTitle(harness: targetHarness, sessionId: sessionId, title: latestTitle)
                        }
                    }

                default:
                    break
                }
            }

            track.mtime = mtime
            track.size = size
            track.lastSeq = maxSeq
            track.title = latestTitle
            tracks[f.path] = track
        }

        // Secondary signal: .dshw-turn.json seq bump (if dsh-whale-widget updated it before zstd flushed)
        if let curTurnSeq = readTurnFileSeq() {
            if lastTurnSeq >= 0 && curTurnSeq > lastTurnSeq && !zstdTriggeredCompletion {
                let activeEntries = tracks.filter {
                    let sid = URL(fileURLWithPath: $0.key).deletingLastPathComponent().lastPathComponent
                    return activeSessionIds.contains(sid)
                }
                let latestEntry = activeEntries.max(by: { $0.value.mtime < $1.value.mtime })
                    ?? tracks.max(by: { $0.value.mtime < $1.value.mtime })
                let latestSid = latestEntry.map { URL(fileURLWithPath: $0.key).deletingLastPathComponent().lastPathComponent } ?? "dsh-turn-\(curTurnSeq)"
                if !wasSessionRecentlyCompleted(latestSid, within: 5.0) && Date().timeIntervalSince(lastAnyCompletionAt) >= 5.0 {
                    activeSessionIds.remove(latestSid)
                    var latestTitle = latestEntry?.value.title ?? ""
                    if latestTitle.isEmpty, let path = latestEntry?.key,
                       let raw = try? Data(contentsOf: URL(fileURLWithPath: path)),
                       let dec = ZstdDecoder.shared.decompress(raw),
                       let txt = String(data: dec, encoding: .utf8) {
                        latestTitle = extractSessionTitle(from: txt.split(separator: "\n", omittingEmptySubsequences: true))
                        if !latestTitle.isEmpty, var tr = tracks[path] {
                            tr.title = latestTitle
                            tracks[path] = tr
                        }
                    }
                    let targetHarness: HarnessKind = (latestEntry?.value.isGLMModel == true) ? .glm : .dsh
                    markSessionCompleted(latestSid, fromTurnFile: true)
                    emit(
                        harness: targetHarness,
                        phase: .completed,
                        sessionId: latestSid,
                        title: latestTitle.isEmpty ? "DeepSeek Harness" : latestTitle,
                        detail: "本轮对话已完成（Turn #\(curTurnSeq)）",
                        eventId: "dsh-turnseq-\(curTurnSeq)"
                    )
                }
            }
            lastTurnSeq = curTurnSeq
        }
    }

    private static func isLifecycleEvent(_ type: String) -> Bool {
        if type == "turn/start"
            || type == "turn/end"
            || type == "turn/error"
            || type == "turn/failed"
            || type == "turn/aborted"
            || type == "turn/cancelled"
            || type == "turn/canceled"
            || type == "tool/call"
            || type == "tool/result"
            || type.hasPrefix("approval/") {
            return true
        }
        return false
    }

    private func emit(
        harness: HarnessKind,
        phase: TaskPhase,
        sessionId: String,
        title: String,
        detail: String,
        eventId: String? = nil,
        isProgressUpdate: Bool = false,
        replacesSessionIds: [String] = [],
        silent: Bool = false
    ) {
        PetStore.shared.ingest(
            harness: harness,
            hostHarness: .dsh,
            phase: phase,
            sessionId: sessionId,
            title: title,
            detail: detail,
            eventId: eventId,
            isProgressUpdate: isProgressUpdate,
            replacesSessionIds: replacesSessionIds,
            silent: silent
        )
    }

    private func markSessionCompleted(_ sessionId: String, fromTurnFile: Bool = false) {
        let now = Date()
        lastCompletedAtBySession[sessionId] = now
        lastAnyCompletionAt = now
        if fromTurnFile {
            lastTurnFileCompletedSessionId = sessionId
        }
        if lastCompletedAtBySession.count > 32 {
            lastCompletedAtBySession = lastCompletedAtBySession.filter { now.timeIntervalSince($0.value) <= 60 }
        }
    }

    private func clearRecentCompletion(for sessionId: String) {
        lastCompletedAtBySession.removeValue(forKey: sessionId)
        if lastTurnFileCompletedSessionId == sessionId || lastTurnFileCompletedSessionId.hasPrefix("dsh-turn-") {
            lastTurnFileCompletedSessionId = ""
            lastAnyCompletionAt = .distantPast
        }
    }

    private func wasSessionRecentlyCompleted(_ sessionId: String, within seconds: TimeInterval) -> Bool {
        let now = Date()
        if let t = lastCompletedAtBySession[sessionId], now.timeIntervalSince(t) < seconds {
            return true
        }
        return false
    }

    private func findRecentSessionFiles(limit: Int) -> [URL] {
        guard FileManager.default.fileExists(atPath: sessionsDir.path) else { return [] }
        var found: [(URL, Date)] = []
        if let enumerator = FileManager.default.enumerator(
            at: sessionsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                if url.lastPathComponent == "session.v4.jsonl.zstd" {
                    let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    let mtime = rv?.contentModificationDate ?? .distantPast
                    found.append((url, mtime))
                }
            }
        }
        return found.sorted { $0.1 > $1.1 }.prefix(limit).map { $0.0 }
    }

    private func readTurnFileSeq() -> Int? {
        guard let data = try? Data(contentsOf: turnFileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let seq = obj["seq"] as? Int else {
            return nil
        }
        return seq
    }

    private func extractCallId(_ data: [String: Any]) -> String {
        if let cid = data["callId"] as? String ?? data["call_id"] as? String ?? data["id"] as? String {
            return cid
        }
        if let msg = data["message"] as? [String: Any],
           let cid = msg["callId"] as? String ?? msg["toolCallId"] as? String {
            return cid
        }
        return ""
    }

    private func extractSessionTitle(from lines: [Substring]) -> String {
        for line in lines.reversed() {
            if line.contains("\"session/title\""),
               let d = line.data(using: .utf8),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let data = o["data"] as? [String: Any],
               let ti = data["title"] as? String, !ti.isEmpty {
                return ti
            }
        }
        // Fallback: first user prompt text if session/title hasn't been generated yet
        for line in lines.prefix(30) {
            if line.contains("\"user\"") || line.contains("\"turn/start\""),
               let d = line.data(using: .utf8),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let data = o["data"] as? [String: Any] {
                if let prompt = data["prompt"] as? String ?? data["text"] as? String ?? data["content"] as? String,
                   !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return prompt.truncated(36)
                }
            }
        }
        return ""
    }

    private func extractDshQuestion(_ data: [String: Any]) -> String {
        if let input = data["input"] as? [String: Any] ?? data["args"] as? [String: Any] {
            if let qs = input["questions"] as? [[String: Any]], let q = qs.first?["question"] as? String {
                return q.truncated(64)
            }
            if let q = input["question"] as? String {
                return q.truncated(64)
            }
        }
        return ""
    }
}
