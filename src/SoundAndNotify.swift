import AppKit
import AVFoundation
import Foundation
import UserNotifications

enum SoundCue: String, CaseIterable {
    case taskDone = "task_done"
    case askInput = "ask_input"
    case approveWait = "approve_wait"
    case errorAlert = "error_alert"

    var stem: String { rawValue }

    var displayName: String {
        switch self {
        case .taskDone: return "任务完成"
        case .askInput: return "等待输入"
        case .approveWait: return "等待授权"
        case .errorAlert: return "任务出错"
        }
    }

    var bundledDefault: String {
        switch self {
        case .taskDone: return "task_done.wav"
        case .askInput: return "ask_input.wav"
        case .approveWait: return "approve_wait.wav"
        case .errorAlert: return "error_alert.wav"
        }
    }

    var fileName: String { bundledDefault }

    var fallbackSystemSound: String {
        switch self {
        case .taskDone: return "Glass"
        case .askInput: return "Ping"
        case .approveWait: return "Submarine"
        case .errorAlert: return "Basso"
        }
    }

    func stem(for harness: HarnessKind?) -> String {
        if let harness = harness {
            return "\(harness.rawValue)_\(stem)"
        }
        return stem
    }
}

enum SoundInstallError: LocalizedError {
    case invalidStem(String)
    case unsupportedExtension(String)
    case invalidAudioFile(String)
    case fileCopyFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidStem(let stem):
            return "无效的提示音标识：\(stem)"
        case .unsupportedExtension(let ext):
            let formats = SoundManager.supportedExtensions.joined(separator: " / ")
            let shown = ext.isEmpty ? "（无扩展名）" : ".\(ext)"
            return "不支持的音频格式 \(shown)。支持的格式：\(formats)"
        case .invalidAudioFile(let name):
            return "无法解码或播放音频文件「\(name)」，请确认文件未损坏且为有效的 macOS 音频格式。"
        case .fileCopyFailed(let reason):
            return "写入自定义提示音失败：\(reason)"
        }
    }
}

final class SoundManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SoundManager()

    static let supportedExtensions: [String] = [
        "wav", "mp3", "m4a", "aac", "caf", "aiff", "aif", "flac"
    ]
    static let usageGuideFileName = "使用说明.txt"

    var customSoundsDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".harness-pet/sounds", isDirectory: true)

    private var activePlayers: [AVAudioPlayer] = []
    private var activeNSSounds: [NSSound] = []
    private var notifAuthorized = false
    private var didConfigureNotifications = false

    override private init() {
        super.init()
        _ = ensureCustomSoundsFolder()
        configureNotifications()
    }

    func configureNotifications() {
        _ = ensureCustomSoundsFolder()
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        guard !didConfigureNotifications else { return }
        didConfigureNotifications = true
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            self?.notifAuthorized = granted
        }
    }

    // MARK: - Custom Sound Directory & Usage Guide

    @discardableResult
    func ensureCustomSoundsFolder() -> URL {
        let fm = FileManager.default
        let dir = customSoundsDirectory
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        writeUsageGuideIfNeeded(in: dir)
        return dir
    }

    private func writeUsageGuideIfNeeded(in dir: URL) {
        let guideURL = dir.appendingPathComponent(Self.usageGuideFileName)
        let guideText = Self.buildUsageGuideText()
        if let existing = try? String(contentsOf: guideURL, encoding: .utf8),
           !existing.contains("HarnessPet"),
           existing == guideText {
            return
        }
        try? guideText.write(to: guideURL, atomically: true, encoding: .utf8)
    }

    private static func buildUsageGuideText() -> String {
        let exts = supportedExtensions.joined(separator: " / ")
        return """
        CuePet 自定义提示音使用说明
        ============================

        支持格式：\(exts)（无需重启，上传或放入文件后立即生效）

        方式一：桌宠菜单一键上传（推荐）
        --------------------------------
        右键点击桌面桌宠（或点击顶部菜单栏图标）→「自定义提示音…」：
        - 可分别为「任务完成 / 等待输入 / 等待授权 / 任务出错」4 种状态上传任意音频并即时试听；
        - 支持「一键上传通用提示音（应用到全部状态）…」；
        - 支持在「按角色单独设置提示音」中为 5 个 AI 角色分别设置专属音效；
        - 随时可一键「恢复默认音效」或「全部恢复默认提示音」。

        方式二：手动拖入音频文件到本目录（~/.harness-pet/sounds/）
        ----------------------------------------------------------
        按以下文件名命名（<ext> 可为 \(exts) 任一扩展名）：

        1. 全局按状态提示音：
           - task_done.<ext>      → 任务完成
           - ask_input.<ext>      → 等待输入
           - approve_wait.<ext>   → 等待授权
           - error_alert.<ext>    → 任务出错

        2. 按角色通用提示音（该角色所有通知共用此音效）：
           - antigravity.<ext>    → Antigravity
           - dsh.<ext>            → DeepSeek
           - glm.<ext>            → ZCode / GLM
           - gpt.<ext>            → GPT / Codex
           - claude.<ext>         → Claude

        3. 按角色 + 按状态精细提示音（如 dsh_task_done.mp3、claude_approve_wait.m4a）：
           - <角色名>_task_done.<ext>
           - <角色名>_ask_input.<ext>
           - <角色名>_approve_wait.<ext>
           - <角色名>_error_alert.<ext>
           （其中 <角色名> 为 antigravity / dsh / glm / gpt / claude）

        生效优先级（由高到低）：
        1) 角色+状态专属音效（<harness>_<cue>.<ext>）
        2) 角色通用音效（<harness>.<ext>）
        3) 全局状态音效（<cue>.<ext>）
        4) 应用内置默认音效
        """ + "\n"
    }

    // MARK: - Resolution, Validation & File Management

    func customSoundFile(forStem stem: String) -> URL? {
        let cleanStem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanStem.isEmpty else { return nil }

        let fm = FileManager.default
        let dir = customSoundsDirectory
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let lowerStem = cleanStem.lowercased()
        let matches = entries.filter { url in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                return false
            }
            let ext = url.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else { return false }
            let fileStem = url.deletingPathExtension().lastPathComponent.lowercased()
            return fileStem == lowerStem
        }

        guard !matches.isEmpty else { return nil }
        return matches.min { a, b in
            let idxA = Self.supportedExtensions.firstIndex(of: a.pathExtension.lowercased()) ?? Int.max
            let idxB = Self.supportedExtensions.firstIndex(of: b.pathExtension.lowercased()) ?? Int.max
            if idxA != idxB { return idxA < idxB }
            return a.lastPathComponent < b.lastPathComponent
        }
    }

    func allCustomSoundFiles() -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: customSoundsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries.filter { url in
            guard url.lastPathComponent != Self.usageGuideFileName else { return false }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                return false
            }
            return Self.supportedExtensions.contains(url.pathExtension.lowercased())
        }
    }

    var hasAnyCustomSounds: Bool {
        !allCustomSoundFiles().isEmpty
    }

    func hasCustomSounds(forHarness harness: HarnessKind) -> Bool {
        if customSoundFile(forStem: harness.rawValue) != nil {
            return true
        }
        return SoundCue.allCases.contains { cue in
            customSoundFile(forStem: cue.stem(for: harness)) != nil
        }
    }

    func resolveSoundURL(for cue: SoundCue, harness: HarnessKind? = nil) -> (url: URL, isCustom: Bool)? {
        if let harness = harness {
            // 1) Per-harness + per-cue custom file: <harness>_<cue>.<ext>
            if let roleCueURL = customSoundFile(forStem: "\(harness.rawValue)_\(cue.stem)") {
                return (roleCueURL, true)
            }
            // 2) Per-harness general custom file: <harness>.<ext>
            if let roleGeneralURL = customSoundFile(forStem: harness.rawValue) {
                return (roleGeneralURL, true)
            }
        }

        // 3) Global per-cue custom file: <cue>.<ext>
        if let globalCueURL = customSoundFile(forStem: cue.stem) {
            return (globalCueURL, true)
        }

        // 4) Bundled default sound
        if let bundled = resolveBundledDefaultURL(for: cue) {
            return (bundled, false)
        }
        return nil
    }

    private func resolveBundledDefaultURL(for cue: SoundCue) -> URL? {
        let defaultName = cue.bundledDefault
        let candidates: [URL] = [
            Bundle.main.resourceURL?.appendingPathComponent("sounds/\(defaultName)"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("assets/sounds/\(defaultName)"),
            URL(fileURLWithPath: "/Applications/CuePet.app/Contents/Resources/sounds/\(defaultName)"),
        ].compactMap { $0 }

        return candidates.first { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    func validateAudioFile(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size > 0 else {
            return false
        }
        if (try? AVAudioPlayer(contentsOf: url)) != nil {
            return true
        }
        if NSSound(contentsOf: url, byReference: false) != nil {
            return true
        }
        return false
    }

    @discardableResult
    func installCustomSound(from sourceURL: URL, stem: String) throws -> URL {
        let cleanStem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanStem.isEmpty,
              !cleanStem.contains("/"),
              !cleanStem.contains("..") else {
            throw SoundInstallError.invalidStem(stem)
        }

        let ext = sourceURL.pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.supportedExtensions.contains(ext) else {
            throw SoundInstallError.unsupportedExtension(ext)
        }
        guard validateAudioFile(at: sourceURL) else {
            throw SoundInstallError.invalidAudioFile(sourceURL.lastPathComponent)
        }

        let fm = FileManager.default
        let dir = ensureCustomSoundsFolder()
        let stagingURL = dir.appendingPathComponent(".\(cleanStem)-\(UUID().uuidString).tmp.\(ext)")
        let destinationURL = dir.appendingPathComponent("\(cleanStem).\(ext)")

        do {
            try fm.copyItem(at: sourceURL, to: stagingURL)
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw SoundInstallError.fileCopyFailed(error.localizedDescription)
        }

        // Remove any prior custom files for this stem across all supported extensions (e.g. task_done.wav -> task_done.mp3)
        removeCustomSound(stem: cleanStem)

        do {
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: stagingURL, to: destinationURL)
            return destinationURL
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw SoundInstallError.fileCopyFailed(error.localizedDescription)
        }
    }

    func removeCustomSound(stem: String) {
        let cleanStem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanStem.isEmpty else { return }
        let lowerStem = cleanStem.lowercased()
        let fm = FileManager.default

        if let entries = try? fm.contentsOfDirectory(
            at: customSoundsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for url in entries {
                let ext = url.pathExtension.lowercased()
                guard Self.supportedExtensions.contains(ext) else { continue }
                if url.deletingPathExtension().lastPathComponent.lowercased() == lowerStem {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    func removeCustomSounds(forHarness harness: HarnessKind) {
        removeCustomSound(stem: harness.rawValue)
        for cue in SoundCue.allCases {
            removeCustomSound(stem: cue.stem(for: harness))
        }
    }

    func removeAllCustomSounds() {
        let fm = FileManager.default
        for url in allCustomSoundFiles() {
            try? fm.removeItem(at: url)
        }
        _ = ensureCustomSoundsFolder()
    }

    // MARK: - Playback & Preview

    func play(_ cue: SoundCue, harness: HarnessKind? = nil, volume: Float, enabled: Bool) {
        guard enabled, volume > 0.01 else { return }
        let clamped = max(0, min(1, volume))
        dispatchOnMain { [weak self] in
            self?.playResolved(cue: cue, harness: harness, volume: clamped)
        }
    }

    func preview(_ cue: SoundCue, harness: HarnessKind? = nil, volume: Float) {
        let previewVolume = max(0.25, min(1.0, volume))
        dispatchOnMain { [weak self] in
            self?.playResolved(cue: cue, harness: harness, volume: previewVolume)
        }
    }

    func previewFile(at url: URL, volume: Float, fallbackSystemSound: String = "Glass") {
        let previewVolume = max(0.25, min(1.0, volume))
        dispatchOnMain { [weak self] in
            guard let self = self else { return }
            if self.playAudioURL(url, volume: previewVolume) {
                return
            }
            self.playFallbackSystemSound(named: fallbackSystemSound, volume: previewVolume)
        }
    }

    private func playResolved(cue: SoundCue, harness: HarnessKind?, volume: Float) {
        if let resolved = resolveSoundURL(for: cue, harness: harness) {
            if playAudioURL(resolved.url, volume: volume) {
                return
            }
            if resolved.isCustom,
               let bundled = resolveBundledDefaultURL(for: cue),
               playAudioURL(bundled, volume: volume) {
                return
            }
        }
        playFallbackSystemSound(named: cue.fallbackSystemSound, volume: volume)
    }

    private func playAudioURL(_ url: URL, volume: Float) -> Bool {
        let clamped = max(0, min(1, volume))
        if let player = try? AVAudioPlayer(contentsOf: url) {
            player.volume = clamped
            player.prepareToPlay()
            if player.play() {
                activePlayers.removeAll { !$0.isPlaying }
                activePlayers.append(player)
                return true
            }
        }
        if let sound = NSSound(contentsOf: url, byReference: false) {
            sound.volume = clamped
            if sound.play() {
                activeNSSounds.removeAll { !$0.isPlaying }
                activeNSSounds.append(sound)
                return true
            }
        }
        return false
    }

    private func playFallbackSystemSound(named name: String, volume: Float) {
        guard let base = NSSound(named: NSSound.Name(name)) else { return }
        let sound = (base.copy() as? NSSound) ?? base
        sound.volume = max(0, min(1, volume))
        if sound.play() {
            activeNSSounds.removeAll { !$0.isPlaying }
            activeNSSounds.append(sound)
        }
    }

    private func dispatchOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    // MARK: - System Notification Banners

    func postSystemBanner(state: HarnessState) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(state.harness.displayName) · \(state.phase.badgeText)"
        content.subtitle = state.title.isEmpty ? state.harness.displayName : state.title
        content.body = state.detail.isEmpty ? state.phase.badgeText : state.detail
        content.userInfo = [
            "harness": state.harness.rawValue,
            "hostHarness": state.hostHarness.rawValue,
            "sessionId": state.sessionId,
            "title": state.title,
            "phase": state.phase.rawValue,
            "projectId": state.projectId ?? "",
        ]
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    func sendSystemBannerIfEnabled(state: HarnessState, enabled: Bool) {
        guard enabled else { return }
        postSystemBanner(state: state)
    }

    func sendSystemBannerIfEnabled(
        harness: HarnessKind,
        hostHarness: HarnessKind? = nil,
        phase: TaskPhase,
        sessionId: String = "",
        title: String,
        detail: String,
        projectId: String? = nil,
        enabled: Bool
    ) {
        guard enabled else { return }
        var state = HarnessState(
            harness: harness,
            hostHarness: hostHarness ?? harness,
            phase: phase,
            sessionId: sessionId,
            title: title,
            detail: detail
        )
        state.projectId = projectId
        postSystemBanner(state: state)
    }

    // MARK: - UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier else { return }

        let info = response.notification.request.content.userInfo
        let rawHarness = info["harness"] as? String ?? ""
        let rawHost = info["hostHarness"] as? String ?? rawHarness
        let personaKind = HarnessKind(rawValue: rawHarness) ?? .antigravity
        let hostKind = HarnessKind(rawValue: rawHost) ?? personaKind
        let sessionId = info["sessionId"] as? String ?? ""
        let title = info["title"] as? String ?? ""
        let rawPhase = info["phase"] as? String ?? ""
        let phase = TaskPhase(rawValue: rawPhase) ?? .completed
        let projectId = info["projectId"] as? String ?? ""

        DispatchQueue.main.async {
            PetStore.shared.acknowledgeSession(hostHarness: hostKind, sessionId: sessionId)
            SessionNavigator.shared.openSession(
                harness: personaKind,
                hostHarness: hostKind,
                sessionId: sessionId,
                title: title,
                phase: phase,
                projectId: projectId.isEmpty ? nil : projectId
            )
        }
    }

    func activateHarnessApp(_ harness: HarnessKind) {
        SessionNavigator.shared.activateAppOnly(harness)
    }
}

typealias SoundAndNotify = SoundManager
