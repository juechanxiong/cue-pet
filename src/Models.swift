import AppKit
import Foundation
import SQLite3

struct HarnessDescriptor {
    let kind: HarnessKind
    let displayName: String
    let shortName: String
    let spriteFileName: String
    let accentColor: NSColor
    let bubbleStrokeColor: NSColor
    let exactBundleIds: [String]
    let bundleIdPrefixes: [String]
    let appBundleNames: [String]
    let nameAliases: [String]
    let namePrefixes: [String]
    let eventAliases: [String]
}

enum HarnessKind: String, CaseIterable, Codable {
    case antigravity
    case dsh
    case glm
    case gpt
    case claude

    /// Single source of truth for all Harness metadata, process matching, and event aliases.
    /// Exhaustive `switch` with NO `default:` ensures adding a new case is compiler-checked everywhere.
    var descriptor: HarnessDescriptor {
        switch self {
        case .antigravity:
            return HarnessDescriptor(
                kind: .antigravity,
                displayName: "Antigravity",
                shortName: "Antigravity",
                spriteFileName: "antigravity.png",
                accentColor: NSColor(calibratedRed: 0.48, green: 0.40, blue: 0.88, alpha: 1.0),
                bubbleStrokeColor: NSColor(calibratedRed: 0.24, green: 0.20, blue: 0.46, alpha: 1.0),
                exactBundleIds: ["com.google.antigravity"],
                bundleIdPrefixes: ["com.google.antigravity."],
                appBundleNames: ["Antigravity"],
                nameAliases: ["antigravity"],
                namePrefixes: ["antigravity "],
                eventAliases: ["antigravity", "gemini", "agy"]
            )
        case .dsh:
            return HarnessDescriptor(
                kind: .dsh,
                displayName: "DeepSeek",
                shortName: "DSH",
                spriteFileName: "dsh.png",
                accentColor: NSColor(calibratedRed: 0.16, green: 0.34, blue: 0.78, alpha: 1.0),
                bubbleStrokeColor: NSColor(calibratedRed: 0.13, green: 0.19, blue: 0.44, alpha: 1.0),
                exactBundleIds: ["com.deepseek.dsh"],
                bundleIdPrefixes: ["com.deepseek."],
                appBundleNames: ["DeepSeek Harness"],
                nameAliases: ["deepseek harness", "dsh", "deepseek"],
                namePrefixes: ["deepseek "],
                eventAliases: ["dsh", "deepseek", "deepseek-harness"]
            )
        case .glm:
            return HarnessDescriptor(
                kind: .glm,
                displayName: "ZCode / GLM",
                shortName: "GLM",
                spriteFileName: "glm.png",
                accentColor: NSColor(calibratedRed: 0.25, green: 0.35, blue: 0.58, alpha: 1.0),
                bubbleStrokeColor: NSColor(calibratedRed: 0.16, green: 0.21, blue: 0.36, alpha: 1.0),
                exactBundleIds: ["dev.zcode.app"],
                bundleIdPrefixes: ["dev.zcode.", "com.zhipuai.", "cn.zhipuai.", "com.chatglm.", "ai.z."],
                appBundleNames: ["ZCode", "ChatGLM", "智谱清言", "GLM", "Zhipu"],
                nameAliases: ["zcode", "chatglm", "智谱清言", "glm", "zhipu"],
                namePrefixes: ["zcode ", "chatglm ", "智谱"],
                eventAliases: ["glm", "zcode", "zhipu", "chatglm", "qingyan", "z.ai", "zai", "智谱", "智谱清言"]
            )
        case .gpt:
            return HarnessDescriptor(
                kind: .gpt,
                displayName: "GPT / Codex",
                shortName: "GPT",
                spriteFileName: "gpt.png",
                accentColor: NSColor(calibratedRed: 0.50, green: 0.46, blue: 0.72, alpha: 1.0),
                bubbleStrokeColor: NSColor(calibratedRed: 0.32, green: 0.28, blue: 0.48, alpha: 1.0),
                exactBundleIds: ["com.openai.codex", "com.openai.chat"],
                bundleIdPrefixes: ["com.openai.codex.", "com.openai.chat."],
                appBundleNames: ["ChatGPT", "Codex"],
                nameAliases: ["chatgpt", "codex"],
                namePrefixes: ["chatgpt ", "codex "],
                eventAliases: ["gpt", "codex", "chatgpt", "openai"]
            )
        case .claude:
            return HarnessDescriptor(
                kind: .claude,
                displayName: "Claude",
                shortName: "Claude",
                spriteFileName: "claude.png",
                accentColor: NSColor(calibratedRed: 0.85, green: 0.45, blue: 0.22, alpha: 1.0),
                bubbleStrokeColor: NSColor(calibratedRed: 0.36, green: 0.20, blue: 0.13, alpha: 1.0),
                exactBundleIds: ["com.anthropic.claudefordesktop"],
                bundleIdPrefixes: ["com.anthropic.claude"],
                appBundleNames: ["Claude"],
                nameAliases: ["claude"],
                namePrefixes: ["claude "],
                eventAliases: ["claude", "anthropic", "claude-code"]
            )
        }
    }

    var displayName: String { descriptor.displayName }
    var shortName: String { descriptor.shortName }
    var spriteFileName: String { descriptor.spriteFileName }
    var accentColor: NSColor { descriptor.accentColor }
    var bubbleStrokeColor: NSColor { descriptor.bubbleStrokeColor }
    var appBundleNames: [String] { descriptor.appBundleNames }
    var exactBundleIds: [String] { descriptor.exactBundleIds }
    var bundleIdPrefixes: [String] { descriptor.bundleIdPrefixes }
    var eventAliases: [String] { descriptor.eventAliases }

    /// Returns whether jumping directly to `sessionId` inside this host requires macOS Accessibility (`AXUIElement`).
    func requiresAXForSession(sessionId: String) -> Bool {
        let sid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        if sid.isEmpty || sid == "default" || sid == "startup-ready" || sid.hasPrefix("sim-") {
            return false
        }
        switch self {
        case .antigravity, .dsh, .glm:
            return true
        case .gpt:
            if sid.hasPrefix("01") { return false }
            let isValidConvId = sid.count >= 16 && sid.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || $0 == "-"
            }
            if isValidConvId {
                if FileManager.default.fileExists(atPath: "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT") {
                    return false
                }
                if let runningURL = Self.gpt.findRunningMainApp()?.bundleURL,
                   FileManager.default.fileExists(atPath: runningURL.appendingPathComponent("Contents/MacOS/ChatGPT").path) {
                    return false
                }
            }
            return true
        case .claude:
            if sid.hasPrefix("chat:") {
                let rawChatId = String(sid.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawChatId.isEmpty { return false }
            }
            if sid.hasPrefix("local_") || UUID(uuidString: sid) != nil {
                return false
            }
            return true
        }
    }

    func requiresAccessibility(forSessionId rawSessionId: String) -> Bool {
        requiresAXForSession(sessionId: rawSessionId)
    }

    // MARK: - Unified Process & Event Matching

    static func fromAlias(_ raw: String) -> HarnessKind? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }
        if let exact = HarnessKind(rawValue: s) { return exact }
        return HarnessKind.allCases.first { $0.eventAliases.contains(s) }
    }

    static func parseEventAlias(_ raw: String) -> HarnessKind? {
        fromAlias(raw)
    }

    static func isHelperProcess(
        bundleId: String?,
        name: String?,
        bundleURL: URL? = nil,
        executableURL: URL? = nil
    ) -> Bool {
        if let bid = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if bid.contains(".helper") || bid.hasSuffix("helper") {
                return true
            }
        }
        let bundleName = bundleURL?.deletingPathExtension().lastPathComponent
        for raw in [name, bundleName, executableURL?.lastPathComponent] {
            if let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !s.isEmpty {
                if s.contains(" helper") || s.hasSuffix("helper") || s.contains("(renderer)") || s.contains("(gpu)") || s.contains("(plugin)") {
                    return true
                }
            }
        }
        return false
    }

    static func detect(
        bundleIdentifier: String?,
        localizedName: String?,
        bundleURL: URL? = nil,
        allowHelperProcesses: Bool = false
    ) -> HarnessKind? {
        let normBid = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !allowHelperProcesses {
            if normBid.contains(".helper") {
                return nil
            }
            if isHelperProcess(bundleId: bundleIdentifier, name: localizedName, bundleURL: bundleURL) {
                return nil
            }
        }

        if !normBid.isEmpty {
            for kind in HarnessKind.allCases where kind.exactBundleIds.contains(normBid) {
                return kind
            }
            for kind in HarnessKind.allCases where kind.bundleIdPrefixes.contains(where: { normBid.hasPrefix($0) }) {
                return kind
            }
        }

        let bundleName = bundleURL?.deletingPathExtension().lastPathComponent
        for candidate in [localizedName, bundleName] {
            guard let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !c.isEmpty else {
                continue
            }
            if !allowHelperProcesses && isHelperProcess(bundleId: nil, name: c) {
                continue
            }
            let lower = c.lowercased()
            for kind in HarnessKind.allCases {
                let d = kind.descriptor
                if d.appBundleNames.contains(where: { $0.caseInsensitiveCompare(c) == .orderedSame })
                    || d.nameAliases.contains(lower)
                    || d.namePrefixes.contains(where: { lower.hasPrefix($0) }) {
                    return kind
                }
            }
        }
        return nil
    }

    static func match(
        bundleIdentifier: String?,
        localizedName: String?,
        bundleName: String? = nil,
        executableURL: URL? = nil
    ) -> HarnessKind? {
        if isHelperProcess(bundleId: bundleIdentifier, name: localizedName ?? bundleName, executableURL: executableURL) {
            return nil
        }
        let syntheticURL = bundleName.map { URL(fileURLWithPath: "/Applications/\($0).app") }
        return detect(
            bundleIdentifier: bundleIdentifier,
            localizedName: localizedName,
            bundleURL: syntheticURL,
            allowHelperProcesses: false
        )
    }

    static func match(runningApp app: NSRunningApplication) -> HarnessKind? {
        guard !app.isTerminated else { return nil }
        if isHelperProcess(bundleId: app.bundleIdentifier, name: app.localizedName, bundleURL: app.bundleURL, executableURL: app.executableURL) {
            return nil
        }
        return detect(
            bundleIdentifier: app.bundleIdentifier,
            localizedName: app.localizedName,
            bundleURL: app.bundleURL,
            allowHelperProcesses: false
        )
    }

    func findRunningMainApp(in running: [NSRunningApplication] = NSWorkspace.shared.runningApplications) -> NSRunningApplication? {
        let candidates = running.filter { app in
            guard !app.isTerminated else { return false }
            if let bid = app.bundleIdentifier?.lowercased(), bid.contains(".helper") {
                return false
            }
            if Self.isHelperProcess(
                bundleId: app.bundleIdentifier,
                name: app.localizedName,
                bundleURL: app.bundleURL,
                executableURL: app.executableURL
            ) {
                return false
            }
            return Self.detect(
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName,
                bundleURL: app.bundleURL,
                allowHelperProcesses: false
            ) == self
        }
        guard !candidates.isEmpty else { return nil }

        let exactIds = Set(exactBundleIds)
        let prefixes = bundleIdPrefixes
        let bundleNamesLower = Set(appBundleNames.map { $0.lowercased() })

        return candidates.max { a, b in
            let scoreA = Self.runningAppScore(a, exactIds: exactIds, prefixes: prefixes, bundleNamesLower: bundleNamesLower)
            let scoreB = Self.runningAppScore(b, exactIds: exactIds, prefixes: prefixes, bundleNamesLower: bundleNamesLower)
            return scoreA < scoreB
        }
    }

    func findRunningApp(in running: [NSRunningApplication] = NSWorkspace.shared.runningApplications) -> NSRunningApplication? {
        findRunningMainApp(in: running)
    }

    var isAppRunning: Bool {
        findRunningMainApp() != nil
    }

    private static func runningAppScore(
        _ app: NSRunningApplication,
        exactIds: Set<String>,
        prefixes: [String],
        bundleNamesLower: Set<String>
    ) -> Int {
        var score = 0
        if app.activationPolicy == .regular {
            score += 100
        } else if app.activationPolicy == .accessory {
            score += 15
        }
        if let bid = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            if exactIds.contains(bid) {
                score += 40
            } else if prefixes.contains(where: { bid.hasPrefix($0) }) {
                score += 20
            }
        } else {
            let locName = (app.localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let urlName = (app.bundleURL?.deletingPathExtension().lastPathComponent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if bundleNamesLower.contains(locName) || bundleNamesLower.contains(urlName) {
                score += 10
            }
        }
        if app.isActive {
            score += 2
        }
        return score
    }
}

enum TaskPhase: String, Codable, Equatable {
    case idle
    case working
    case needsInput    // question / prompt waiting for user reply
    case needsApproval // command / permission approval waiting for user
    case completed
    case error

    var isUrgentAttention: Bool {
        self == .needsInput || self == .needsApproval
    }

    var badgeText: String {
        switch self {
        case .idle: return "待命"
        case .working: return "进行中"
        case .needsInput: return "等待你输入"
        case .needsApproval: return "等待你授权"
        case .completed: return "任务完成"
        case .error: return "任务出错"
        }
    }

    var badgeColor: NSColor {
        switch self {
        case .idle: return NSColor(calibratedWhite: 0.55, alpha: 1.0)
        case .working: return NSColor(calibratedRed: 0.22, green: 0.53, blue: 0.94, alpha: 1.0)
        case .needsInput: return NSColor(calibratedRed: 0.93, green: 0.52, blue: 0.10, alpha: 1.0)
        case .needsApproval: return NSColor(calibratedRed: 0.88, green: 0.26, blue: 0.22, alpha: 1.0)
        case .completed: return NSColor(calibratedRed: 0.14, green: 0.66, blue: 0.38, alpha: 1.0)
        case .error: return NSColor(calibratedRed: 0.82, green: 0.18, blue: 0.22, alpha: 1.0)
        }
    }

    var priority: Int {
        switch self {
        case .needsApproval: return 50
        case .needsInput: return 45
        case .error: return 35
        case .completed: return 30
        case .working: return 20
        case .idle: return 0
        }
    }

    static func fromAlias(_ raw: String) -> TaskPhase? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "idle": return .idle
        case "working", "running", "progress": return .working
        case "needs_input", "needsinput", "question", "ask": return .needsInput
        case "needs_approval", "needsapproval", "approval", "permission": return .needsApproval
        case "completed", "done", "complete": return .completed
        case "error", "failed": return .error
        default: return nil
        }
    }
}

struct HarnessState: Equatable {
    /// Display / persona harness (controls mascot sprite, accent color, and badge).
    var harness: HarnessKind
    /// Actual host application where the session runs (controls click-to-jump navigation and app lifecycle).
    var hostHarness: HarnessKind
    var phase: TaskPhase
    var sessionId: String
    var title: String
    var detail: String
    var eventId: String
    var projectId: String?
    var updatedAt: Date
    var acknowledged: Bool
    var hostAppWasRunning: Bool

    init(
        harness: HarnessKind,
        hostHarness: HarnessKind? = nil,
        phase: TaskPhase = .idle,
        sessionId: String = "",
        title: String = "",
        detail: String = "",
        eventId: String = "",
        projectId: String? = nil,
        updatedAt: Date = .distantPast,
        acknowledged: Bool = true,
        hostAppWasRunning: Bool = false
    ) {
        self.harness = harness
        self.hostHarness = hostHarness ?? harness
        self.phase = phase
        self.sessionId = sessionId
        self.title = title
        self.detail = detail
        self.eventId = eventId
        self.projectId = projectId
        self.updatedAt = updatedAt
        self.acknowledged = acknowledged
        self.hostAppWasRunning = hostAppWasRunning
    }
}

struct PetIncomingEvent: Codable {
    let harness: String
    let hostHarness: String?
    let phase: String
    let sessionId: String?
    let title: String?
    let detail: String?
    let eventId: String?
    let projectId: String?
    let timestamp: Double?
    let isSubagent: Bool?
    let isProgressUpdate: Bool?
    let replacesSessionIds: [String]?

    init(
        harness: String,
        hostHarness: String? = nil,
        phase: String,
        sessionId: String? = nil,
        title: String? = nil,
        detail: String? = nil,
        eventId: String? = nil,
        projectId: String? = nil,
        timestamp: Double? = nil,
        isSubagent: Bool? = nil,
        isProgressUpdate: Bool? = nil,
        replacesSessionIds: [String]? = nil
    ) {
        self.harness = harness
        self.hostHarness = hostHarness
        self.phase = phase
        self.sessionId = sessionId
        self.title = title
        self.detail = detail
        self.eventId = eventId
        self.projectId = projectId
        self.timestamp = timestamp
        self.isSubagent = isSubagent
        self.isProgressUpdate = isProgressUpdate
        self.replacesSessionIds = replacesSessionIds
    }
}

// MARK: - WAL-Safe Read-Only SQLite Opener

/// Opens SQLite databases in strictly read-only mode without failing on checkpointed WAL databases.
/// When a WAL-mode database has no `-wal` / `-shm` files on disk, `mode=ro` fails on first schema
/// read with `SQLITE_CANTOPEN (14)` because a read-only connection cannot create `-shm`.
/// `SQLiteReadOnly.open` tries `file:<path>?mode=ro` when `<path>-wal` exists (probing `PRAGMA schema_version`
/// to confirm readability), and immediately falls back to `file:<path>?mode=ro&immutable=1`.
enum SQLiteReadOnly {
    static func open(path: String, busyTimeoutMs: Int32 = 300) -> OpaquePointer? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        // When `<path>-wal` exists, open strictly in WAL-aware read-only mode (`immutable: false`)
        // and NEVER fall back to `immutable=1` (which ignores live WAL commits).
        if FileManager.default.fileExists(atPath: path + "-wal") {
            return openAndProbe(uri: fileURI(forPath: path, immutable: false), busyTimeoutMs: busyTimeoutMs)
        }
        // When no `-wal` file exists, open with `immutable=1` directly so `libsqlite3` never spams
        // Unified Log with `cannot open <path>-wal` errors on checkpointed databases.
        if let db = openAndProbe(uri: fileURI(forPath: path, immutable: true), busyTimeoutMs: busyTimeoutMs) {
            return db
        }
        // Race fallback in case `<path>-wal` was created right after the first check.
        if FileManager.default.fileExists(atPath: path + "-wal") {
            return openAndProbe(uri: fileURI(forPath: path, immutable: false), busyTimeoutMs: busyTimeoutMs)
        }
        return nil
    }

    static func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let cstr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: cstr)
    }

    private static func fileURI(forPath path: String, immutable: Bool) -> String {
        var encoded = ""
        encoded.reserveCapacity(path.utf8.count + 16)
        for ch in path {
            switch ch {
            case "%": encoded.append("%25")
            case "?": encoded.append("%3f")
            case "#": encoded.append("%23")
            case " ": encoded.append("%20")
            default: encoded.append(ch)
            }
        }
        return immutable ? "file:\(encoded)?mode=ro&immutable=1" : "file:\(encoded)?mode=ro"
    }

    private static func openAndProbe(uri: String, busyTimeoutMs: Int32) -> OpaquePointer? {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK, let handle = db else {
            if let handle = db { sqlite3_close(handle) }
            return nil
        }
        sqlite3_busy_timeout(handle, busyTimeoutMs)

        var stmt: OpaquePointer?
        let prepRc = sqlite3_prepare_v2(handle, "PRAGMA schema_version;", -1, &stmt, nil)
        if prepRc == SQLITE_OK, let stmt = stmt {
            let stepRc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            if stepRc == SQLITE_ROW || stepRc == SQLITE_DONE || stepRc == SQLITE_BUSY || stepRc == SQLITE_LOCKED {
                return handle
            }
            sqlite3_close(handle)
            return nil
        }
        if let stmt = stmt {
            sqlite3_finalize(stmt)
        }
        if prepRc == SQLITE_BUSY || prepRc == SQLITE_LOCKED {
            return handle
        }
        sqlite3_close(handle)
        return nil
    }
}

// MARK: - Inode & Partial-Line Safe Tail Reader

/// Tracks file inode, byte offset, and trailing incomplete UTF-8 bytes (`remainder`) across polls.
/// Automatically resets to offset 0 when a log/JSONL file is truncated or atomically replaced (`os.replace`),
/// and only yields complete `\n`-terminated UTF-8 lines so partial mid-write JSON lines are never dropped.
final class LineBufferedTailReader {
    private(set) var path: String
    private(set) var inode: UInt64 = 0
    private(set) var offset: UInt64 = 0
    private var remainder = Data()
    private let maxRemainderBytes: Int

    init(path: String = "", startAtEnd: Bool = false, maxRemainderBytes: Int = 2 * 1024 * 1024) {
        self.path = path
        self.maxRemainderBytes = maxRemainderBytes
        if startAtEnd && !path.isEmpty {
            seekToEnd(ofPath: path)
        }
    }

    convenience init(url: URL, startAtEnd: Bool = false, maxRemainderBytes: Int = 2 * 1024 * 1024) {
        self.init(path: url.path, startAtEnd: startAtEnd, maxRemainderBytes: maxRemainderBytes)
    }

    func seekToEnd(ofPath targetPath: String? = nil) {
        let resolved = targetPath ?? path
        path = resolved
        remainder.removeAll(keepingCapacity: true)
        guard !resolved.isEmpty,
              let attrs = try? FileManager.default.attributesOfItem(atPath: resolved) else {
            inode = 0
            offset = 0
            return
        }
        inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        offset = (attrs[.size] as? UInt64) ?? 0
    }

    func reset(offset newOffset: UInt64 = 0, inode newInode: UInt64? = nil) {
        offset = newOffset
        if let newInode = newInode {
            inode = newInode
        }
        remainder.removeAll(keepingCapacity: true)
    }

    func readNewLines() -> [String] {
        guard !path.isEmpty else { return [] }
        return readNewLines(fromPath: path)
    }

    func readNewLines(from url: URL) -> [String] {
        readNewLines(fromPath: url.path)
    }

    func readNewLines(fromPath targetPath: String) -> [String] {
        guard !targetPath.isEmpty,
              let attrs = try? FileManager.default.attributesOfItem(atPath: targetPath) else {
            return []
        }
        let currentSize = (attrs[.size] as? UInt64) ?? 0
        let currentInode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0

        if path != targetPath || (inode != 0 && currentInode != 0 && currentInode != inode) || currentSize < offset {
            path = targetPath
            inode = currentInode
            offset = 0
            remainder.removeAll(keepingCapacity: true)
        } else if inode == 0 {
            inode = currentInode
        }

        guard currentSize > offset,
              let fh = FileHandle(forReadingAtPath: targetPath) else {
            return []
        }
        defer { try? fh.close() }

        do {
            try fh.seek(toOffset: offset)
            guard let chunk = try fh.readToEnd(), !chunk.isEmpty else { return [] }
            offset += UInt64(chunk.count)

            if remainder.isEmpty {
                remainder = chunk
            } else {
                remainder.append(chunk)
            }

            var lines: [String] = []
            let newline = UInt8(ascii: "\n")
            let cr = UInt8(ascii: "\r")
            var searchStart = remainder.startIndex

            while let nlIndex = remainder[searchStart...].firstIndex(of: newline) {
                var endIndex = nlIndex
                if endIndex > searchStart && remainder[remainder.index(before: endIndex)] == cr {
                    endIndex = remainder.index(before: endIndex)
                }
                let lineData = remainder[searchStart..<endIndex]
                let line = String(data: lineData, encoding: .utf8) ?? String(decoding: lineData, as: UTF8.self)
                lines.append(line)
                searchStart = remainder.index(after: nlIndex)
            }

            if searchStart == remainder.endIndex {
                remainder.removeAll(keepingCapacity: true)
            } else if searchStart > remainder.startIndex {
                remainder = Data(remainder[searchStart..<remainder.endIndex])
            }

            if remainder.count > maxRemainderBytes {
                remainder.removeAll()
            }
            return lines
        } catch {
            return []
        }
    }
}

struct PetSettings: Codable {
    var petSize: CGFloat = 112
    var soundEnabled: Bool = true
    var soundVolume: Float = 0.8
    var showProgressPill: Bool = true
    var autoDismissCompletedSec: Double = 22
    var systemBannerEnabled: Bool = false
    var snapToEdges: Bool = true
    var muteSubagents: Bool = true
    var muteCodexHeartbeats: Bool = true
    var followMouseFocus: Bool = true
    var backgroundWorkingOverridesClick: Bool = false
    var windowX: Double? = nil
    var windowY: Double? = nil
    var anchorX: Double? = nil
    var anchorY: Double? = nil
    var edgeOffsetX: Double? = nil
    var edgeOffsetY: Double? = nil
    var anchorScreenWidth: Double? = nil
    var anchorScreenHeight: Double? = nil
    var snappedLeft: Bool = false
    var lastHarness: String = HarnessKind.antigravity.rawValue
    var customSoundLabels: [String: String] = [:]
    var customSpriteLabels: [String: String] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        petSize = try c.decodeIfPresent(CGFloat.self, forKey: .petSize) ?? 112
        soundEnabled = try c.decodeIfPresent(Bool.self, forKey: .soundEnabled) ?? true
        soundVolume = try c.decodeIfPresent(Float.self, forKey: .soundVolume) ?? 0.8
        showProgressPill = try c.decodeIfPresent(Bool.self, forKey: .showProgressPill) ?? true
        autoDismissCompletedSec = try c.decodeIfPresent(Double.self, forKey: .autoDismissCompletedSec) ?? 22
        systemBannerEnabled = try c.decodeIfPresent(Bool.self, forKey: .systemBannerEnabled) ?? false
        snapToEdges = try c.decodeIfPresent(Bool.self, forKey: .snapToEdges) ?? true
        muteSubagents = try c.decodeIfPresent(Bool.self, forKey: .muteSubagents) ?? true
        muteCodexHeartbeats = try c.decodeIfPresent(Bool.self, forKey: .muteCodexHeartbeats) ?? true
        followMouseFocus = try c.decodeIfPresent(Bool.self, forKey: .followMouseFocus) ?? true
        backgroundWorkingOverridesClick = try c.decodeIfPresent(Bool.self, forKey: .backgroundWorkingOverridesClick) ?? false
        windowX = try c.decodeIfPresent(Double.self, forKey: .windowX)
        windowY = try c.decodeIfPresent(Double.self, forKey: .windowY)
        anchorX = try c.decodeIfPresent(Double.self, forKey: .anchorX)
        anchorY = try c.decodeIfPresent(Double.self, forKey: .anchorY)
        edgeOffsetX = try c.decodeIfPresent(Double.self, forKey: .edgeOffsetX)
        edgeOffsetY = try c.decodeIfPresent(Double.self, forKey: .edgeOffsetY)
        anchorScreenWidth = try c.decodeIfPresent(Double.self, forKey: .anchorScreenWidth)
        anchorScreenHeight = try c.decodeIfPresent(Double.self, forKey: .anchorScreenHeight)
        snappedLeft = try c.decodeIfPresent(Bool.self, forKey: .snappedLeft) ?? false
        lastHarness = try c.decodeIfPresent(String.self, forKey: .lastHarness) ?? HarnessKind.antigravity.rawValue
        customSoundLabels = try c.decodeIfPresent([String: String].self, forKey: .customSoundLabels) ?? [:]
        customSpriteLabels = try c.decodeIfPresent([String: String].self, forKey: .customSpriteLabels) ?? [:]
    }

    /// Returns the human-readable filename for a customized sound stem if its audio file currently exists on disk.
    /// Dynamically falls back to the actual on-disk filename when files are manually added/replaced/deleted in Finder.
    func customSoundDisplayLabel(forStem stem: String) -> String? {
        guard let onDiskURL = SoundManager.shared.customSoundFile(forStem: stem) else {
            return nil
        }
        if let saved = customSoundLabels[stem]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            let savedExt = (saved as NSString).pathExtension.lowercased()
            let diskExt = onDiskURL.pathExtension.lowercased()
            if savedExt.isEmpty || savedExt == diskExt {
                return saved
            }
        }
        return onDiskURL.lastPathComponent
    }

    /// Returns the human-readable filename for a customized character sprite if `~/.harness-pet/sprites/<kind>.png` exists.
    func customSpriteDisplayLabel(for kind: HarnessKind) -> String? {
        guard let onDiskURL = SpriteManager.shared.customSpriteFile(for: kind) else {
            return nil
        }
        if let saved = customSpriteLabels[kind.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            return saved
        }
        return onDiskURL.lastPathComponent
    }

    static var fileURL: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".harness-pet", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }

    static func load() -> PetSettings {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(PetSettings.self, from: data) else {
            return PetSettings()
        }
        return decoded
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }
}

extension String {
    func truncated(_ maxLen: Int) -> String {
        let trimmed = self.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        if trimmed.count <= maxLen { return trimmed }
        return String(trimmed.prefix(max(1, maxLen - 1))) + "…"
    }
}
