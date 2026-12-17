import Foundation

/// Monitors Claude across ALL 4 modes:
/// 1) Claude.app Desktop Chat (`https://claude.ai` inside Electron):
///    - Real-time OPFS JSONL stream `~/Library/Application Support/Claude/File System/**/t/**` (`{"v":2}` header:
///      `chat.hub_send_attempt` / `chat.message_send` -> `.working`, `chat.turn_complete` -> `.completed` / `.error`)
///    - Conversation UUID & title resolution from `IndexedDB/https_claude.ai_0.indexeddb.leveldb` + `Local Storage/leveldb`
/// 2) Claude Code CLI (`~/.claude/projects/**/*.jsonl`)
/// 3) Claude Desktop Code (`~/Library/Application Support/Claude/claude-code-sessions/**/*.jsonl`)
/// 4) Claude Cowork / Local Agent Mode (`~/Library/Application Support/Claude/local-agent-mode-sessions/**/*.jsonl` + `~/Library/Logs/Claude/main.log`)
/// Also pairs with Claude Code hook events pushed to `~/.harness-pet/events.jsonl` via EventFileMonitor.
final class ClaudeMonitor {
    private struct Track {
        var reader: LineBufferedTailReader
        var sessionTitle: String
        var pendingAskId: String?
        var isGLMModel: Bool = false
    }

    private struct IDBCacheEntry {
        var mtime: Date
        var size: UInt64
        var titles: [String: String]
        var latestTranscriptUuid: String
    }

    private struct OPFSHeaderCacheEntry {
        let mtime: Date
        let isV2Stream: Bool
    }

    private let queue = DispatchQueue(label: "com.agy.harnesspet.claude")
    private let roots: [URL]
    private let claudeAppSupportDir: URL
    private let opfsRootDir: URL
    private let indexedDBDir: URL
    private let localStorageDir: URL
    private let mainLogURL: URL
    private var timer: DispatchSourceTimer?
    private var tracks: [String: Track] = [:]
    private var opfsReaders: [String: LineBufferedTailReader] = [:]
    private var opfsHeaderCache: [String: OPFSHeaderCacheEntry] = [:]
    private var cachedJsonlFiles: [URL] = []
    private var cachedOPFSFiles: [URL] = []
    private var lastDirScanAt: Date = .distantPast
    private var lastOPFSScanAt: Date = .distantPast
    private var idbCache: [String: IDBCacheEntry] = [:]
    private var webChatTitles: [String: String] = [:]
    private var latestWebChatUuid: String = ""
    private var activeWebTurnSessionId: String = ""
    private var lastWebCompletedAt: Date = .distantPast
    private lazy var mainLogReader = LineBufferedTailReader(url: mainLogURL, startAtEnd: true)
    private var initialized = false

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let appSup = home.appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
        self.claudeAppSupportDir = appSup
        self.roots = [
            home.appendingPathComponent(".claude/projects", isDirectory: true),
            appSup.appendingPathComponent("claude-code-sessions", isDirectory: true),
            appSup.appendingPathComponent("local-agent-mode-sessions", isDirectory: true),
        ]
        self.opfsRootDir = appSup.appendingPathComponent("File System", isDirectory: true)
        self.indexedDBDir = appSup.appendingPathComponent("IndexedDB/https_claude.ai_0.indexeddb.leveldb", isDirectory: true)
        self.localStorageDir = appSup.appendingPathComponent("Local Storage/leveldb", isDirectory: true)
        self.mainLogURL = home.appendingPathComponent("Library/Logs/Claude/main.log")
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.8, repeating: 1.0, leeway: .milliseconds(250))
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
            cachedJsonlFiles = findRecentJsonl(limit: 15)
            lastDirScanAt = now
        }
        if !initialized || now.timeIntervalSince(lastOPFSScanAt) >= 1.5 {
            cachedOPFSFiles = findActiveOPFSStreams()
            lastOPFSScanAt = now
        }
        let jsonlFiles = cachedJsonlFiles
        let opfsFiles = cachedOPFSFiles

        if !initialized {
            for f in jsonlFiles {
                tracks[f.path] = Track(
                    reader: LineBufferedTailReader(url: f, startAtEnd: true),
                    sessionTitle: inferTitle(from: f)
                )
            }
            for f in opfsFiles {
                opfsReaders[f.path] = LineBufferedTailReader(url: f, startAtEnd: true)
            }
            refreshClaudeWebMetadata()
            mainLogReader.seekToEnd(ofPath: mainLogURL.path)
            initialized = true
            return
        }

        // 1) Claude Code CLI / Desktop Code / Cowork JSONL sessions (1s stat/tail on active tracked files)
        for f in jsonlFiles {
            var track = tracks[f.path] ?? Track(
                reader: LineBufferedTailReader(url: f, startAtEnd: false),
                sessionTitle: inferTitle(from: f)
            )
            let lines = track.reader.readNewLines(from: f)
            if !lines.isEmpty {
                processJsonlLines(lines, url: f, track: &track)
            }
            tracks[f.path] = track
        }

        // 2) Claude.app Desktop Chat real-time OPFS telemetry stream (`{"v":2}` JSONL)
        for f in opfsFiles {
            let reader = opfsReaders[f.path] ?? LineBufferedTailReader(url: f, startAtEnd: false)
            opfsReaders[f.path] = reader
            let lines = reader.readNewLines(from: f)
            if !lines.isEmpty {
                processOPFSStreamLines(lines)
            }
        }

        // 3) Claude Desktop main.log ([LocalAgentModeSessionManager] / [LAM] active session permission fallback)
        pollMainLog()
    }

    private func emit(
        harness: HarnessKind = .claude,
        phase: TaskPhase,
        sessionId: String,
        title: String,
        detail: String,
        eventId: String? = nil,
        isSubagent: Bool = false,
        isProgressUpdate: Bool = false,
        replacesSessionIds: [String] = [],
        silent: Bool = false
    ) {
        PetStore.shared.ingest(
            harness: harness,
            hostHarness: .claude,
            phase: phase,
            sessionId: sessionId,
            title: title,
            detail: detail,
            eventId: eventId,
            isSubagent: isSubagent,
            isProgressUpdate: isProgressUpdate,
            replacesSessionIds: replacesSessionIds,
            silent: silent
        )
    }

    // MARK: - Claude.app Desktop Chat OPFS Stream (`chat.hub_send_attempt` / `chat.turn_complete`)

    private func processOPFSStreamLines(_ lines: [String]) {
        var sawTurnStart = false
        var pendingCompletion: (at: Int64, isError: Bool, isAborted: Bool)?

        for rawLine in lines where rawLine.contains("\"chat.") {
            guard let ld = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: ld) as? [String: Any] else { continue }
            let type = (obj["type"] as? String) ?? ""
            guard type == "action" else { continue }
            let name = (obj["name"] as? String) ?? ""
            let at = (obj["at"] as? NSNumber)?.int64Value ?? Int64(Date().timeIntervalSince1970 * 1000)
            let more = (obj["more"] as? [String: Any]) ?? [:]

            if name == "chat.hub_send_attempt" || name == "chat.message_send" {
                sawTurnStart = true
                lastWebCompletedAt = .distantPast
            } else if name == "chat.turn_complete" {
                let outcome = ((more["outcome"] as? String) ?? "").lowercased()
                let verdict = ((more["verdict"] as? String) ?? "").lowercased()
                let aborted = outcome == "aborted" || outcome == "cancelled" || outcome == "canceled" || verdict == "aborted"
                let errored = outcome == "error" || outcome == "failed" || verdict == "error"
                pendingCompletion = (at: at, isError: errored, isAborted: aborted)
            } else if name == "chat.turn_abort" || name == "chat.message_stop" || name == "chat.stop" {
                pendingCompletion = (at: at, isError: false, isAborted: true)
            } else if name == "chat.message_stream_complete" && pendingCompletion == nil {
                pendingCompletion = (at: at, isError: false, isAborted: false)
            }
        }

        if let comp = pendingCompletion {
            // `page.rq_cache_persist` flushes the updated conversation UUID & title into IndexedDB ~50ms after `chat.turn_complete`
            queue.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                guard let self = self else { return }
                self.refreshClaudeWebMetadata()
                let info = self.currentWebSessionInfo()
                let startedSid = self.activeWebTurnSessionId
                self.activeWebTurnSessionId = ""
                var aliases = ["claude-chat"]
                if !startedSid.isEmpty && startedSid != info.sessionId {
                    aliases.append(startedSid)
                }

                if comp.isAborted {
                    self.emit(
                        phase: .idle,
                        sessionId: info.sessionId,
                        title: info.title,
                        detail: "",
                        replacesSessionIds: aliases,
                        silent: true
                    )
                } else if comp.isError {
                    self.emit(
                        phase: .error,
                        sessionId: info.sessionId,
                        title: info.title,
                        detail: "Claude 回复出错，请切回查看",
                        eventId: "claude-web-err-\(comp.at)",
                        replacesSessionIds: aliases
                    )
                } else {
                    let now = Date()
                    guard now.timeIntervalSince(self.lastWebCompletedAt) >= 3.5 else {
                        if !startedSid.isEmpty && startedSid != info.sessionId {
                            self.emit(
                                phase: .completed,
                                sessionId: info.sessionId,
                                title: info.title,
                                detail: "本轮回复已完成，点击切回 Claude",
                                replacesSessionIds: aliases,
                                silent: true
                            )
                        }
                        return
                    }
                    self.lastWebCompletedAt = now
                    self.emit(
                        phase: .completed,
                        sessionId: info.sessionId,
                        title: info.title,
                        detail: "本轮回复已完成，点击切回 Claude",
                        eventId: "claude-web-done-\(comp.at)",
                        replacesSessionIds: aliases
                    )
                }
            }
        } else if sawTurnStart {
            refreshClaudeWebMetadata()
            let info = currentWebSessionInfo()
            let prevStarted = activeWebTurnSessionId
            activeWebTurnSessionId = info.sessionId
            var aliases = ["claude-chat"]
            if prevStarted == "claude-chat" { aliases.append(prevStarted) }
            emit(
                phase: .working,
                sessionId: info.sessionId,
                title: info.title,
                detail: "Claude 正在思考与回复中…",
                replacesSessionIds: aliases
            )
        }
    }

    private func currentWebSessionInfo() -> (sessionId: String, title: String) {
        if !latestWebChatUuid.isEmpty {
            let ti = webChatTitles[latestWebChatUuid] ?? "Claude 对话"
            return ("chat:\(latestWebChatUuid)", ti)
        }
        return ("claude-chat", "Claude 对话")
    }

    /// Incrementally extracts active conversation UUID and human-readable titles (both ASCII/Latin1 and UTF-16LE CJK)
    /// from Claude Desktop's IndexedDB & Local Storage LevelDB files whenever their mtime/size changes.
    private func refreshClaudeWebMetadata() {
        let fm = FileManager.default

        // 1) Local Storage leveldb `.log` (fast check for latest `conversation_uuid`)
        if fm.fileExists(atPath: localStorageDir.path),
           let items = try? fm.contentsOfDirectory(at: localStorageDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) {
            let logs = items.filter { $0.pathExtension == "log" }
                .sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a < b
                }
            for logURL in logs {
                if let uid = extractLatestUuidFromLocalStorage(logURL), !uid.isEmpty {
                    latestWebChatUuid = uid
                }
            }
        }

        // 2) IndexedDB `https_claude.ai_0.indexeddb.leveldb` (`.ldb` + `.log` sorted oldest -> newest so latest title wins)
        guard fm.fileExists(atPath: indexedDBDir.path),
              let items = try? fm.contentsOfDirectory(
                  at: indexedDBDir,
                  includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else { return }

        let dbFiles = items
            .filter { $0.pathExtension == "ldb" || $0.pathExtension == "log" }
            .sorted { a, b in
                let ma = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let mb = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if ma != mb { return ma < mb }
                return a.lastPathComponent < b.lastPathComponent
            }

        var mergedTitles: [String: String] = [:]
        var newestLogUuid: String = ""

        for url in dbFiles {
            let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = rv?.contentModificationDate ?? .distantPast
            let size = UInt64(rv?.fileSize ?? 0)
            guard size > 0 else { continue }

            let entry: IDBCacheEntry
            if let cached = idbCache[url.path], cached.mtime == mtime && cached.size == size {
                entry = cached
            } else {
                let parsed = parseIndexedDBFile(url)
                entry = IDBCacheEntry(mtime: mtime, size: size, titles: parsed.titles, latestTranscriptUuid: parsed.latestUuid)
                idbCache[url.path] = entry
            }

            for (k, v) in entry.titles {
                mergedTitles[k] = v
            }
            if url.pathExtension == "log" && !entry.latestTranscriptUuid.isEmpty {
                newestLogUuid = entry.latestTranscriptUuid
            }
        }

        if !mergedTitles.isEmpty {
            webChatTitles = mergedTitles
        }
        if !newestLogUuid.isEmpty {
            latestWebChatUuid = newestLogUuid
        }
    }

    private func extractLatestUuidFromLocalStorage(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let slice = data.count > 65536 ? data.suffix(65536) : data[...]
        let text = String(decoding: slice, as: UTF8.self)
        var lastUuid: String?

        // Match `"conversation_uuid":"<36-char-uuid>"` or `claude-ai:typed-turns:v2` entries
        let needle = "\"conversation_uuid\":\""
        var searchRange = text.startIndex..<text.endIndex
        while let r = text.range(of: needle, range: searchRange) {
            let after = r.upperBound
            if let end = text.index(after, offsetBy: 36, limitedBy: text.endIndex) {
                let candidate = String(text[after..<end])
                if UUID(uuidString: candidate) != nil {
                    lastUuid = candidate
                }
                searchRange = end..<text.endIndex
            } else {
                break
            }
        }
        return lastUuid
    }

    private func parseIndexedDBFile(_ url: URL) -> (titles: [String: String], latestUuid: String) {
        guard let data = try? Data(contentsOf: url), data.count > 48 else { return ([:], "") }
        var titles: [String: String] = [:]
        var latestUuid = ""

        let uuidNeedle = Array("uuid\"$".utf8)
        let nameNeedle = Array("\"\u{04}name".utf8)
        let hubNeedle = Array("hub_transcript".utf8)

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count
            var i = 0
            while i <= count - 46 {
                // Fast scan for `uuid"$`
                if base[i] == uuidNeedle[0]
                    && base[i + 1] == uuidNeedle[1]
                    && base[i + 2] == uuidNeedle[2]
                    && base[i + 3] == uuidNeedle[3]
                    && base[i + 4] == uuidNeedle[4]
                    && base[i + 5] == uuidNeedle[5] {
                    let uidStart = i + 6
                    if uidStart + 36 <= count,
                       let uid = decodeASCIIUUID(base: base, offset: uidStart) {
                        let afterUid = uidStart + 36

                        // Check within 120 bytes after UUID for `"\x04name` (V8 serialized conversation title)
                        let scanEnd = min(count, afterUid + 120)
                        if let namePos = findBytes(haystack: base, range: afterUid..<scanEnd, needle: nameNeedle) {
                            let valOffset = namePos + nameNeedle.count
                            if let title = decodeV8String(base: base, count: count, offset: valOffset) {
                                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty {
                                    titles[uid] = trimmed.truncated(40)
                                }
                            }
                        }

                        // Check within 90 bytes before UUID for `hub_transcript` (identifies active chat transcript)
                        let backStart = max(0, i - 90)
                        if findBytes(haystack: base, range: backStart..<i, needle: hubNeedle) != nil {
                            latestUuid = uid
                        }

                        i = afterUid
                        continue
                    }
                }
                i += 1
            }
        }

        return (titles, latestUuid)
    }

    private func decodeASCIIUUID(base: UnsafePointer<UInt8>, offset: Int) -> String? {
        // Quick structural check: hyphens at 8, 13, 18, 23
        guard base[offset + 8] == 0x2d,
              base[offset + 13] == 0x2d,
              base[offset + 18] == 0x2d,
              base[offset + 23] == 0x2d else { return nil }
        for k in 0..<36 {
            if k == 8 || k == 13 || k == 18 || k == 23 { continue }
            let b = base[offset + k]
            let isHex = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
            if !isHex { return nil }
        }
        let buf = UnsafeBufferPointer(start: base + offset, count: 36)
        return String(decoding: buf, as: UTF8.self).lowercased()
    }

    private func findBytes(haystack: UnsafePointer<UInt8>, range: Range<Int>, needle: [UInt8]) -> Int? {
        let n = needle.count
        guard n > 0, range.count >= n else { return nil }
        let limit = range.upperBound - n
        var idx = range.lowerBound
        while idx <= limit {
            var match = true
            for k in 0..<n where haystack[idx + k] != needle[k] {
                match = false
                break
            }
            if match { return idx }
            idx += 1
        }
        return nil
    }

    private func decodeV8String(base: UnsafePointer<UInt8>, count: Int, offset: Int) -> String? {
        var idx = offset
        // V8 ValueSerializer pads with 0x00 before TwoByteString ('c') for 16-bit alignment
        while idx < count && base[idx] == 0x00 {
            idx += 1
        }
        guard idx < count else { return nil }
        let tag = base[idx]
        idx += 1

        var byteLen = 0
        var shift = 0
        while idx < count && shift < 28 {
            let b = Int(base[idx])
            idx += 1
            byteLen |= (b & 0x7f) << shift
            if (b & 0x80) == 0 { break }
            shift += 7
        }
        guard byteLen > 0 && byteLen <= 512 && idx + byteLen <= count else { return nil }

        if tag == 0x22 { // '"' OneByteString (ISO-8859-1 / ASCII)
            let data = Data(bytes: base + idx, count: byteLen)
            return String(data: data, encoding: .isoLatin1)
        } else if tag == 0x63 { // 'c' TwoByteString (UTF-16LE)
            let data = Data(bytes: base + idx, count: byteLen)
            return String(data: data, encoding: .utf16LittleEndian)
        }
        return nil
    }

    private func findActiveOPFSStreams() -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: opfsRootDir.path) else { return [] }
        let magic = Data("{\"v\":".utf8)
        var found: [(URL, Date)] = []
        var livePaths: Set<String> = []

        if let en = fm.enumerator(
            at: opfsRootDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in en {
                let path = url.path
                if path.contains("/Paths/") || path.contains("/Origins/") { continue }
                let rv = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey])
                guard rv?.isRegularFile == true, (rv?.fileSize ?? 0) >= 7 else { continue }
                let mtime = rv?.contentModificationDate ?? .distantPast
                livePaths.insert(path)

                // Cache 5-byte magic header check by (path, mtime) to avoid re-opening unchanged OPFS files
                if let cached = opfsHeaderCache[path], cached.mtime == mtime {
                    if cached.isV2Stream {
                        found.append((url, mtime))
                    }
                    continue
                }

                guard let fh = try? FileHandle(forReadingFrom: url) else { continue }
                let head = fh.readData(ofLength: 5)
                try? fh.close()
                let isV2 = (head == magic)
                opfsHeaderCache[path] = OPFSHeaderCacheEntry(mtime: mtime, isV2Stream: isV2)
                if isV2 {
                    found.append((url, mtime))
                }
            }
        }

        if opfsHeaderCache.count > 400 {
            opfsHeaderCache = opfsHeaderCache.filter { livePaths.contains($0.key) }
        }
        return found.sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    private func isDedicatedSubagentFile(_ url: URL) -> Bool {
        let p = url.path
        if p.contains("/subagents/") { return true }
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.hasPrefix("agent-") || stem.hasPrefix("subagent-")
    }

    private func processJsonlLines(_ lines: [String], url: URL, track: inout Track) {
        let sid = inferSessionId(from: url)
        let fileIsSubagent = isDedicatedSubagentFile(url)
        for rawLine in lines where !rawLine.isEmpty {
            guard let ld = rawLine.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: ld) as? [String: Any] else { continue }

            let recType = (obj["type"] as? String) ?? ""
            let isSidechain = fileIsSubagent || ((obj["isSidechain"] as? Bool) ?? false)
            let uuid = (obj["uuid"] as? String) ?? UUID().uuidString

            if recType == "summary", let summary = obj["summary"] as? String, !summary.isEmpty {
                track.sessionTitle = summary.truncated(40)
                if !isSidechain {
                    let targetHarness: HarnessKind = track.isGLMModel ? .glm : .claude
                    PetStore.shared.updateSessionTitle(harness: targetHarness, sessionId: sid, title: track.sessionTitle)
                }
                continue
            }

            if recType == "system" {
                let subtype = ((obj["subtype"] as? String) ?? "").lowercased()
                if subtype == "turn_duration" && !isSidechain {
                    track.pendingAskId = nil
                    let targetHarness: HarnessKind = track.isGLMModel ? .glm : .claude
                    // Safety-net: if a Claude Code turn finished (`turn_duration`) without an assistant `end_turn`
                    // (e.g. local command, cancelled tool, or abrupt stop), never leave the session stuck in `.working`!
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        let stillWorking = PetStore.shared.sessions.values.contains {
                            $0.hostHarness == .claude && $0.sessionId == sid && $0.phase == .working
                        }
                        if stillWorking {
                            self?.emit(
                                harness: targetHarness,
                                phase: .idle,
                                sessionId: sid,
                                title: "",
                                detail: "",
                                silent: true
                            )
                        }
                    }
                }
                continue
            }

            if recType == "user" {
                if track.pendingAskId != nil {
                    track.pendingAskId = nil
                }
                let targetHarness: HarnessKind = track.isGLMModel ? .glm : .claude
                let actorName = track.isGLMModel ? "GLM" : "Claude"
                let userInfo = inspectClaudeUserRecord(obj)

                // User pressed Esc / Ctrl+C in Claude Code (`[Request interrupted by user]`): relax to `.idle`!
                if userInfo.isInterrupt {
                    emit(
                        harness: targetHarness,
                        phase: .idle,
                        sessionId: sid,
                        title: track.sessionTitle,
                        detail: "",
                        isSubagent: isSidechain,
                        silent: true
                    )
                    continue
                }

                emit(
                    harness: targetHarness,
                    phase: .working,
                    sessionId: sid,
                    title: track.sessionTitle,
                    detail: userInfo.isToolResult ? "\(actorName) 继续思考与执行…" : "\(actorName) 正在处理指令…",
                    isSubagent: isSidechain,
                    isProgressUpdate: userInfo.isToolResult
                )
                continue
            }

            if recType == "assistant" {
                let msg = (obj["message"] as? [String: Any]) ?? obj
                let modelName = ((msg["model"] as? String) ?? (obj["model"] as? String) ?? "").lowercased()
                if modelName.contains("glm") || modelName.contains("zhipu") || modelName.contains("bigmodel") || modelName.contains("z.ai") {
                    track.isGLMModel = true
                } else if modelName.contains("claude") || modelName.contains("anthropic") {
                    track.isGLMModel = false
                }
                let targetHarness: HarnessKind = track.isGLMModel ? .glm : .claude
                let actorName = track.isGLMModel ? "GLM" : "Claude"
                let stopReason = (msg["stop_reason"] as? String) ?? ""
                let isApiError = ((obj["isApiErrorMessage"] as? Bool) ?? (msg["isApiErrorMessage"] as? Bool) ?? false)
                let content = msg["content"] as? [[String: Any]] ?? []

                var hasAskUser = false
                var askText = ""
                var activeTool = ""
                var textSnippet = ""

                for block in content {
                    let bType = (block["type"] as? String) ?? ""
                    if bType == "tool_use" {
                        let name = (block["name"] as? String) ?? ""
                        let id = (block["id"] as? String) ?? uuid
                        if name == "AskUserQuestion" || name == "ask_user_question" {
                            hasAskUser = true
                            track.pendingAskId = id
                            if let input = block["input"] as? [String: Any] {
                                if let qs = input["questions"] as? [[String: Any]], let q = qs.first?["question"] as? String {
                                    askText = q.truncated(64)
                                } else if let q = input["question"] as? String {
                                    askText = q.truncated(64)
                                }
                            }
                        } else if !name.isEmpty {
                            activeTool = name
                        }
                    } else if bType == "text", let t = block["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        textSnippet = t.truncated(72)
                    }
                }

                if isApiError || stopReason == "refusal" || stopReason == "model_context_window_exceeded" {
                    track.pendingAskId = nil
                    emit(
                        harness: targetHarness,
                        phase: .error,
                        sessionId: sid,
                        title: track.sessionTitle,
                        detail: textSnippet.isEmpty ? "\(actorName) 执行报错，请切回查看" : textSnippet,
                        eventId: "claude-err-\(uuid)",
                        isSubagent: isSidechain
                    )
                } else if hasAskUser {
                    emit(
                        harness: targetHarness,
                        phase: .needsInput,
                        sessionId: sid,
                        title: track.sessionTitle,
                        detail: askText.isEmpty ? "\(actorName) 正在向你提问，等你回复" : "提问：\(askText)",
                        eventId: "claude-ask-\(uuid)",
                        isSubagent: isSidechain
                    )
                } else if stopReason == "end_turn" || stopReason == "stop_sequence" || stopReason == "max_tokens" {
                    // Terminal assistant stop reasons (`end_turn`, `stop_sequence`, `max_tokens`) transition cleanly to `.completed`
                    track.pendingAskId = nil
                    emit(
                        harness: targetHarness,
                        phase: .completed,
                        sessionId: sid,
                        title: track.sessionTitle,
                        detail: textSnippet.isEmpty ? "本轮任务已完成，点击切回 \(actorName)" : textSnippet,
                        eventId: "claude-done-\(uuid)",
                        isSubagent: isSidechain
                    )
                } else if !activeTool.isEmpty {
                    emit(
                        harness: targetHarness,
                        phase: .working,
                        sessionId: sid,
                        title: track.sessionTitle,
                        detail: "正在执行工具: \(activeTool)",
                        isSubagent: isSidechain,
                        isProgressUpdate: true
                    )
                } else if !textSnippet.isEmpty {
                    emit(
                        harness: targetHarness,
                        phase: .working,
                        sessionId: sid,
                        title: track.sessionTitle,
                        detail: textSnippet,
                        isSubagent: isSidechain,
                        isProgressUpdate: true
                    )
                }
            }
        }
    }

    private func inspectClaudeUserRecord(_ obj: [String: Any]) -> (isInterrupt: Bool, isToolResult: Bool) {
        let msg = (obj["message"] as? [String: Any]) ?? obj
        if let s = msg["content"] as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[Request interrupted by user") {
                return (true, false)
            }
            return (false, false)
        }
        if let blocks = msg["content"] as? [[String: Any]] {
            var sawToolResult = false
            for b in blocks {
                let bType = (b["type"] as? String) ?? ""
                if bType == "tool_result" {
                    sawToolResult = true
                }
                if let txt = (b["text"] as? String) ?? (b["content"] as? String) {
                    if txt.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[Request interrupted by user") {
                        return (true, sawToolResult)
                    }
                }
            }
            return (false, sawToolResult)
        }
        return (false, false)
    }

    private func pollMainLog() {
        let lines = mainLogReader.readNewLines(from: mainLogURL)
        guard !lines.isEmpty else { return }

        for s in lines where !s.isEmpty {
            guard s.contains("[LocalAgentModeSessionManager]") || s.contains("[LAM]") else { continue }
            let lower = s.lowercased()
            // Ignore shutdown / restart / snapshot flush messages
            if lower.contains("quit:")
                || lower.contains("restart:")
                || lower.contains("shutdown")
                || lower.contains("snapshot(s) queued")
                || lower.contains("0 pending") {
                continue
            }
            if lower.contains("permission") && (lower.contains("prompt") || lower.contains("request") || lower.contains("pending")) {
                guard HarnessKind.claude.findRunningMainApp() != nil else { continue }
                let lineHash = s.hashValue
                DispatchQueue.main.async { [weak self] in
                    // Never emit a standalone orphan "claude-desktop" urgent session without a real active Claude session
                    guard let activeSession = PetStore.shared.sessions.values
                        .filter({ $0.hostHarness == .claude && $0.phase == .working && !$0.sessionId.isEmpty && $0.sessionId != "claude-desktop" })
                        .max(by: { $0.updatedAt < $1.updatedAt }) else {
                        return
                    }
                    self?.emit(
                        harness: activeSession.harness,
                        phase: .needsApproval,
                        sessionId: activeSession.sessionId,
                        title: activeSession.title.isEmpty ? "Claude Desktop" : activeSession.title,
                        detail: "Claude 请求权限确认",
                        eventId: "claude-log-perm-\(activeSession.sessionId)-\(lineHash)"
                    )
                }
            }
        }
    }

    private func findRecentJsonl(limit: Int) -> [URL] {
        var found: [(URL, Date)] = []
        for root in roots where FileManager.default.fileExists(atPath: root.path) {
            if let en = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let url as URL in en {
                    if url.pathExtension == "jsonl" {
                        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                        found.append((url, mtime))
                    }
                }
            }
        }
        return found.sorted { $0.1 > $1.1 }.prefix(limit).reversed().map { $0.0 }
    }

    private func inferSessionId(from url: URL) -> String {
        // Dedicated subagent JSONLs (e.g. `.../local_<id>/subagents/agent-xyz.jsonl`) must keep their own subagent ID
        // so they never collide with or poison the parent `local_<id>` session!
        if isDedicatedSubagentFile(url) {
            return url.deletingPathExtension().lastPathComponent
        }
        // Check path components for Claude Desktop's `local_<id>` session identifier first
        for comp in url.pathComponents.reversed() {
            let stem = comp.hasSuffix(".jsonl") ? String(comp.dropLast(6)) : comp
            if stem.hasPrefix("local_") {
                return stem
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private func inferTitle(from url: URL) -> String {
        let dir = url.deletingLastPathComponent().lastPathComponent
        if dir.isEmpty || dir == "projects" { return "Claude 会话" }
        return "Claude · \(dir.truncated(24))"
    }
}
