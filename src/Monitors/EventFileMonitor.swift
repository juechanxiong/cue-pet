import Darwin
import Foundation

/// Watches ~/.harness-pet/events.jsonl for instant push events from:
/// - Antigravity global lifecycle hooks (SessionStart / PreInvocation / PreToolUse(ask_question) / PostToolUse / Stop)
/// - Claude Code hooks (Stop / Notification / PermissionRequest / PreToolUse / PostToolUse / UserPromptSubmit)
/// - Any external CLI or custom script appending a JSON line
final class EventFileMonitor {
    private let maxEventsFileBytes: UInt64 = 2 * 1024 * 1024
    private let compactKeepTailBytes: UInt64 = 64 * 1024

    private let queue = DispatchQueue(label: "com.agy.harnesspet.eventfile")
    private let fileURL: URL
    private var inode: UInt64 = 0
    private var offset: UInt64 = 0
    private var remainder = Data()
    private var processedLineHashes: Set<UInt64> = []
    private var processedLineOrder: [UInt64] = []
    private var timer: DispatchSourceTimer?

    init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".harness-pet", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("events.jsonl")
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: Data())
        }
        // Start from current EOF so stale historical events don't replay on app launch,
        // and seed the last 64KB line hashes so external tail-preserving rotations never replay pre-launch lines.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) {
            let size = (attrs[.size] as? UInt64) ?? 0
            self.offset = size
            self.inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            seedRecentLineHashes(fileSize: size)
        }
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.35, repeating: 0.35, leeway: .milliseconds(80))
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
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? UInt64 else {
            return
        }
        let curInode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0

        if (curInode != 0 && inode != 0 && curInode != inode) || size < offset {
            // File was atomically rotated/compacted or truncated
            inode = curInode
            offset = 0
            remainder.removeAll(keepingCapacity: true)
        } else if inode == 0 {
            inode = curInode
        }

        if size > offset {
            guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return }
            do {
                try fh.seek(toOffset: offset)
                let chunk = fh.readDataToEndOfFile()
                try? fh.close()
                offset += UInt64(chunk.count)
                let lines = consumeCompleteLines(chunk)
                let decoder = JSONDecoder()
                for line in lines {
                    let h = fnv1a64(line)
                    if !recordProcessedHash(h) {
                        continue
                    }
                    guard let lineData = line.data(using: .utf8),
                          let ev = try? decoder.decode(PetIncomingEvent.self, from: lineData),
                          let harness = parseHarness(ev.harness),
                          let phase = parsePhase(ev.phase) else {
                        continue
                    }
                    // Ignore events older than 2 minutes if a burst happens
                    if let ts = ev.timestamp, Date().timeIntervalSince1970 - ts > 120 {
                        continue
                    }
                    let hostHarness = ev.hostHarness.flatMap { parseHarness($0) } ?? harness
                    let trimmedProj = ev.projectId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let projectId: String? = trimmedProj.isEmpty ? nil : trimmedProj

                    emit(
                        harness: harness,
                        hostHarness: hostHarness,
                        phase: phase,
                        sessionId: ev.sessionId ?? "",
                        title: ev.title ?? "",
                        detail: ev.detail ?? "",
                        eventId: ev.eventId,
                        projectId: projectId,
                        isSubagent: ev.isSubagent ?? false,
                        isProgressUpdate: ev.isProgressUpdate ?? false,
                        replacesSessionIds: ev.replacesSessionIds ?? []
                    )
                }
            } catch {
                try? fh.close()
                return
            }
        }

        // Safe EOF compaction when events.jsonl exceeds 2MB and no partial line is buffered
        if offset > maxEventsFileBytes && remainder.isEmpty {
            compactAtEOF(expectedSize: offset)
        }
    }

    private func emit(
        harness: HarnessKind,
        hostHarness: HarnessKind,
        phase: TaskPhase,
        sessionId: String,
        title: String,
        detail: String,
        eventId: String?,
        projectId: String?,
        isSubagent: Bool,
        isProgressUpdate: Bool,
        replacesSessionIds: [String]
    ) {
        PetStore.shared.ingest(
            harness: harness,
            hostHarness: hostHarness,
            phase: phase,
            sessionId: sessionId,
            title: title,
            detail: detail,
            eventId: eventId,
            projectId: projectId,
            isSubagent: isSubagent,
            isProgressUpdate: isProgressUpdate,
            replacesSessionIds: replacesSessionIds
        )
    }

    private func consumeCompleteLines(_ chunk: Data) -> [String] {
        guard !chunk.isEmpty else { return [] }
        remainder.append(chunk)

        var lines: [String] = []
        var start = 0
        let nl = UInt8(ascii: "\n")
        remainder.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count
            for i in 0..<count where base[i] == nl {
                if i > start {
                    let slice = UnsafeBufferPointer(start: base + start, count: i - start)
                    let str = String(decoding: slice, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !str.isEmpty {
                        lines.append(str)
                    }
                }
                start = i + 1
            }
        }
        if start == 0 {
            return []
        } else if start < remainder.count {
            remainder = remainder.subdata(in: start..<remainder.count)
        } else {
            remainder.removeAll(keepingCapacity: true)
        }
        return lines
    }

    private func compactAtEOF(expectedSize: UInt64) {
        guard let checkAttrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let liveSize = checkAttrs[.size] as? UInt64,
              liveSize == expectedSize,
              let fh = try? FileHandle(forReadingFrom: fileURL) else {
            return
        }
        let seekOffset = liveSize > compactKeepTailBytes ? (liveSize - compactKeepTailBytes) : 0
        if seekOffset > 0 {
            try? fh.seek(toOffset: seekOffset)
        }
        var tail = fh.readDataToEndOfFile()
        try? fh.close()

        let nl = UInt8(ascii: "\n")
        if seekOffset > 0 {
            if let firstNL = tail.firstIndex(of: nl) {
                let nextIdx = tail.index(after: firstNL)
                tail = nextIdx < tail.endIndex ? Data(tail[nextIdx...]) : Data()
            } else {
                tail = Data()
            }
        }
        if !tail.isEmpty && tail.last != nl {
            if let lastNL = tail.lastIndex(of: nl) {
                tail = Data(tail[...lastNL])
            } else {
                tail = Data()
            }
        }

        let tmpPath = "\(fileURL.path).compact.\(ProcessInfo.processInfo.processIdentifier)"
        let tmpURL = URL(fileURLWithPath: tmpPath)
        do {
            try tail.write(to: tmpURL)
            if Darwin.rename(tmpPath, fileURL.path) == 0 {
                if let newAttrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) {
                    self.inode = (newAttrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                    self.offset = (newAttrs[.size] as? UInt64) ?? UInt64(tail.count)
                    self.remainder.removeAll(keepingCapacity: true)
                }
            } else {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    private func seedRecentLineHashes(fileSize: UInt64) {
        guard fileSize > 0, let fh = try? FileHandle(forReadingFrom: fileURL) else { return }
        defer { try? fh.close() }
        let readBack = min(fileSize, compactKeepTailBytes + 4096)
        if fileSize > readBack {
            try? fh.seek(toOffset: fileSize - readBack)
        }
        let data = fh.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        var parts = text.split(separator: "\n", omittingEmptySubsequences: true)
        if fileSize > readBack && !parts.isEmpty {
            parts.removeFirst()
        }
        for raw in parts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                _ = recordProcessedHash(fnv1a64(trimmed))
            }
        }
    }

    private func fnv1a64(_ s: String) -> UInt64 {
        var h: UInt64 = 14_695_981_039_346_656_037
        for b in s.utf8 {
            h ^= UInt64(b)
            h &*= 1_099_511_628_211
        }
        return h
    }

    private func recordProcessedHash(_ h: UInt64) -> Bool {
        if processedLineHashes.contains(h) { return false }
        processedLineHashes.insert(h)
        processedLineOrder.append(h)
        if processedLineOrder.count > 1600 {
            let dropCount = 500
            for old in processedLineOrder.prefix(dropCount) {
                processedLineHashes.remove(old)
            }
            processedLineOrder.removeFirst(dropCount)
        }
        return true
    }

    private func parseHarness(_ raw: String) -> HarnessKind? {
        HarnessKind.fromAlias(raw)
    }

    private func parsePhase(_ raw: String) -> TaskPhase? {
        TaskPhase.fromAlias(raw)
    }
}
