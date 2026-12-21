import AppKit
import Foundation

struct SessionKey: Hashable {
    let harness: HarnessKind
    let sessionId: String
}

final class PetStore {
    static let shared = PetStore()

    static let genericSessionTitles: Set<String> = [
        "antigravity 会话",
        "antigravity 对话",
        "gpt / codex 会话",
        "gpt / chatgpt",
        "gpt / chatgpt 会话",
        "chatgpt 会话",
        "codex 会话",
        "codex 云端任务",
        "claude 会话",
        "claude 对话",
        "claude 桌面会话",
        "deepseek 会话",
        "deepseek 对话",
        "dsh 会话",
        "zcode / glm 会话",
        "zcode 会话",
        "glm 会话",
        "glm / 智谱 会话",
    ]

    static func isVirtualSessionId(_ id: String) -> Bool {
        let s = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty || s == "default" || s == "startup-ready" || s.hasPrefix("sim-")
    }

    static func isGenericSessionTitle(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.isEmpty { return true }
        return genericSessionTitles.contains(s)
    }

    private(set) var settings: PetSettings
    /// Per-session state table so multiple concurrent sessions inside the SAME app
    /// (e.g. 3 Antigravity conversations running simultaneously) NEVER clobber each other's
    /// completion / waiting-for-input alerts or sessionId navigation targets!
    private(set) var sessions: [SessionKey: HarnessState] = [:]
    private(set) var activeHarness: HarnessKind
    private(set) var activeSessionKey: SessionKey?
    private(set) var focusedHarness: HarnessKind?
    private(set) var bubbleVisible: Bool = false

    var onChange: (() -> Void)?

    private var seenEventIds: Set<String> = []
    private var seenEventOrder: [String] = []
    private var knownSubagentKeys: Set<String> = []
    private var knownSubagentOrder: [String] = []
    private var knownTopLevelKeys: Set<String> = []
    private var knownTopLevelOrder: [String] = []
    private var lastCompletionAlertAt: [String: Date] = [:]
    private var autoDismissTimers: [SessionKey: Timer] = [:]
    private var staleWorkingTimer: Timer?
    private var pinnedAlertKey: SessionKey?
    private var manualOverrideHarness: HarnessKind?
    private var manualOverrideSetAt: Date = .distantPast
    private var workingStartedAt: [SessionKey: Date] = [:]
    private var lastUserClickAt: Date = .distantPast

    private init() {
        let loaded = PetSettings.load()
        self.settings = loaded
        self.activeHarness = HarnessKind(rawValue: loaded.lastHarness) ?? .antigravity

        staleWorkingTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            self?.relaxStaleWorkingStates()
        }
    }

    /// Aggregated summary state per HarnessKind (highest-priority non-virtual session in that harness).
    var states: [HarnessKind: HarnessState] {
        var result: [HarnessKind: HarnessState] = [:]
        for h in HarnessKind.allCases {
            result[h] = topSession(for: h) ?? HarnessState(harness: h)
        }
        return result
    }

    /// Exact session state currently being displayed by the pet & bubble.
    var currentState: HarnessState {
        if let key = activeSessionKey, let st = sessions[key], st.harness == activeHarness {
            return st
        }
        return topSession(for: activeHarness) ?? HarnessState(harness: activeHarness)
    }

    /// All unacknowledged urgent (needsInput / needsApproval) sessions across ALL harnesses.
    var urgentSessions: [HarnessState] {
        sessions.values
            .filter { $0.phase.isUrgentAttention && !$0.acknowledged }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// All unacknowledged completed / error notification sessions across ALL harnesses.
    /// Background harnesses (apps the user is NOT currently looking at) sort ahead of
    /// the frontmost harness so noisy foreground completions never hide cross-harness alerts.
    var unackedResultSessions: [HarnessState] {
        let front = liveFrontmostHarness()
        return sessions.values
            .filter { ($0.phase == .completed || $0.phase == .error) && !$0.acknowledged }
            .sorted { a, b in
                let aBg = (front != nil && a.hostHarness != front && a.harness != front)
                let bBg = (front != nil && b.hostHarness != front && b.harness != front)
                if aBg != bBg { return aBg }
                return a.updatedAt > b.updatedAt
            }
    }

    /// Combined actionable alert queue (urgent first, then unacknowledged completed/error),
    /// enabling `1/N ▸` cycling even across multiple sessions within the same App!
    var pendingAlertSessions: [HarnessState] {
        urgentSessions + unackedResultSessions
    }

    var urgentHarnesses: [HarnessKind] {
        var seen = Set<HarnessKind>()
        return urgentSessions.compactMap { s in
            if seen.insert(s.harness).inserted { return s.harness }
            return nil
        }
    }

    var workingSessions: [HarnessState] {
        sessions.values
            .filter { $0.phase == .working && !Self.isVirtualSessionId($0.sessionId) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Active or recently notified non-virtual sessions for a specific harness (for direct menu jump!).
    func sessionsForMenu(harness: HarnessKind, limit: Int = 5) -> [HarnessState] {
        sessions.values
            .filter { $0.harness == harness && !Self.isVirtualSessionId($0.sessionId) }
            .sorted { a, b in
                if a.phase.priority != b.phase.priority { return a.phase.priority > b.phase.priority }
                return a.updatedAt > b.updatedAt
            }
            .prefix(limit)
            .map { $0 }
    }

    func sessionsForMenu(for harness: HarnessKind, limit: Int = 5) -> [HarnessState] {
        sessionsForMenu(harness: harness, limit: limit)
    }

    private func topSession(for harness: HarnessKind) -> HarnessState? {
        let list = sessions.values.filter { $0.harness == harness && !Self.isVirtualSessionId($0.sessionId) }
        return list.max { a, b in
            let pa = effectivePriority(a)
            let pb = effectivePriority(b)
            if pa != pb { return pa < pb }
            return a.updatedAt < b.updatedAt
        }
    }

    private func effectivePriority(_ s: HarnessState) -> Int {
        if s.phase.isUrgentAttention && !s.acknowledged { return 100 + s.phase.priority }
        if (s.phase == .completed || s.phase == .error) && !s.acknowledged { return 70 + s.phase.priority }
        if s.phase == .working { return 40 }
        return 0
    }

    func updateSettings(_ mutate: (inout PetSettings) -> Void) {
        mutate(&settings)
        settings.save()
        recomputeActiveTarget()
        onChange?()
    }

    func hasUnacknowledgedResult(for kind: HarnessKind) -> Bool {
        sessions.values.contains {
            ($0.hostHarness == kind || $0.harness == kind)
                && ($0.phase == .completed || $0.phase == .error)
                && !$0.acknowledged
        }
    }

    func userActivatedHarness(
        _ kind: HarnessKind,
        pid: pid_t? = nil,
        clickLocation: CGPoint? = nil,
        acknowledgeVisibleResults: Bool = true,
        isDirectClick: Bool = false
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let now = Date()
            self.focusedHarness = kind
            self.lastUserClickAt = now
            self.manualOverrideHarness = nil
            self.manualOverrideSetAt = .distantPast

            // NEVER wipe unacked completed/error notifications from OTHER harnesses when the user
            // clicks inside the current app (e.g. working in Antigravity while GPT/DSH/Claude finishes).
            // Within the clicked/activated app itself, acknowledge ONLY the session currently visible
            // in that window (e.g. `/c/<sessionId>` in Antigravity), so clicking inside the completed
            // session — or clicking it in the sidebar — immediately dismisses its green bubble without
            // falsely clearing a different unread session in the sidebar!
            if acknowledgeVisibleResults {
                self.acknowledgeVisibleSessionsOnMain(
                    for: kind,
                    pid: pid,
                    clickLocation: clickLocation,
                    isDirectClick: isDirectClick,
                    at: now
                )
            }

            let prevHarness = self.activeHarness
            let prevKey = self.activeSessionKey
            let prevBubble = self.bubbleVisible
            self.recomputeActiveTarget()
            if prevHarness != self.activeHarness || prevKey != self.activeSessionKey || prevBubble != self.bubbleVisible {
                self.onChange?()
            }
        }
    }

    /// Releases focused-harness pinning when the user switches to a non-Harness app
    /// (e.g. Chrome/Slack/Finder), so any active background task immediately surfaces.
    func userDeactivatedHarnessApps() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard self.focusedHarness != nil else { return }
            self.focusedHarness = nil
            let prevHarness = self.activeHarness
            let prevKey = self.activeSessionKey
            let prevBubble = self.bubbleVisible
            self.recomputeActiveTarget()
            if prevHarness != self.activeHarness || prevKey != self.activeSessionKey || prevBubble != self.bubbleVisible {
                self.onChange?()
            }
        }
    }

    func acknowledgeVisibleSessionsForHost(
        _ kind: HarnessKind,
        pid: pid_t? = nil,
        clickLocation: CGPoint? = nil,
        isDirectClick: Bool = true
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.acknowledgeVisibleSessionsOnMain(
                for: kind,
                pid: pid,
                clickLocation: clickLocation,
                isDirectClick: isDirectClick,
                at: Date()
            )
        }
    }

    private func acknowledgeVisibleSessionsOnMain(
        for kind: HarnessKind,
        pid: pid_t?,
        clickLocation: CGPoint?,
        isDirectClick: Bool,
        at now: Date
    ) {
        let ownResults = sessions.filter {
            ($0.value.hostHarness == kind || $0.value.harness == kind)
                && ($0.value.phase == .completed || $0.value.phase == .error)
                && !$0.value.acknowledged
        }
        guard !ownResults.isEmpty else { return }

        // Brief guard against swallowing a bubble that popped up in the middle of an already-in-flight click/Cmd+Tab
        let minAge: TimeInterval = isDirectClick ? 0.35 : 0.80
        var eligibleEntries: [(key: SessionKey, state: HarnessState)] = []
        for (k, existing) in ownResults {
            if Self.isVirtualSessionId(k.sessionId) || now.timeIntervalSince(existing.updatedAt) >= minAge {
                eligibleEntries.append((key: k, state: existing))
            } else if autoDismissTimers[k] == nil {
                scheduleAutoDismissIfNeeded(for: k)
            }
        }
        guard !eligibleEntries.isEmpty else { return }

        // Fast path: virtual preview/startup bubbles require no AX lookup
        if eligibleEntries.allSatisfy({ Self.isVirtualSessionId($0.key.sessionId) }) {
            for entry in eligibleEntries {
                acknowledgeOrRemoveKey(entry.key)
            }
            finishVisibleAcknowledgmentOnMain()
            return
        }

        SessionNavigator.shared.filterVisibleCompletedSessions(
            host: kind,
            pid: pid,
            clickLocation: clickLocation,
            candidates: eligibleEntries.map(\.state)
        ) { [weak self] matchedIds in
            guard let self = self else { return }
            var didAckAny = false
            for entry in eligibleEntries {
                guard let live = self.sessions[entry.key],
                      (live.phase == .completed || live.phase == .error),
                      !live.acknowledged else {
                    continue
                }
                let shouldAck: Bool
                if let matchedIds = matchedIds {
                    shouldAck = Self.isVirtualSessionId(entry.key.sessionId) || matchedIds.contains(live.sessionId)
                } else {
                    shouldAck = true
                }
                if shouldAck {
                    self.acknowledgeOrRemoveKey(entry.key)
                    didAckAny = true
                }
            }
            if didAckAny {
                self.finishVisibleAcknowledgmentOnMain()
            }
        }
    }

    private func finishVisibleAcknowledgmentOnMain() {
        recomputeActiveTarget()
        let cur = currentState
        let curIsAlert = (cur.phase.isUrgentAttention || cur.phase == .completed || cur.phase == .error) && !cur.acknowledged
        if !curIsAlert {
            bubbleVisible = false
        }
        onChange?()
    }

    func selectHarnessManually(_ harness: HarnessKind, showBubble: Bool = true) {
        manualOverrideHarness = harness
        manualOverrideSetAt = Date()
        activeHarness = harness
        if let top = topSession(for: harness) {
            let key = SessionKey(harness: harness, sessionId: top.sessionId)
            activeSessionKey = key
            pinnedAlertKey = (top.phase.isUrgentAttention && !top.acknowledged) ? key : nil
        } else if let virtualAlert = sessions.first(where: { $0.key.harness == harness && !$0.value.acknowledged && $0.value.phase != .idle }) {
            activeSessionKey = virtualAlert.key
            pinnedAlertKey = virtualAlert.value.phase.isUrgentAttention ? virtualAlert.key : nil
        } else {
            activeSessionKey = nil
            pinnedAlertKey = nil
        }
        settings.lastHarness = harness.rawValue
        settings.save()
        if showBubble {
            let st = currentState
            bubbleVisible = (st.phase != .idle)
        }
        onChange?()
    }

    func cycleNextAlertSession() {
        let alerts = pendingAlertSessions
        guard alerts.count > 1 else { return }
        let curIdx = alerts.firstIndex(where: { SessionKey(harness: $0.harness, sessionId: $0.sessionId) == activeSessionKey }) ?? 0
        let next = alerts[(curIdx + 1) % alerts.count]
        let nextKey = SessionKey(harness: next.harness, sessionId: next.sessionId)
        pinnedAlertKey = nextKey
        manualOverrideHarness = nil
        manualOverrideSetAt = .distantPast
        activeHarness = next.harness
        activeSessionKey = nextKey
        bubbleVisible = true
        settings.lastHarness = activeHarness.rawValue
        onChange?()
    }

    func acknowledgeCurrent() {
        dismissBubble()
    }

    func dismissBubble() {
        if let key = activeSessionKey, sessions[key] != nil {
            acknowledgeOrRemoveKey(key)
        }
        recomputeActiveTarget()
        let cur = currentState
        let curIsAlert = (cur.phase.isUrgentAttention || cur.phase == .completed || cur.phase == .error) && !cur.acknowledged
        if !curIsAlert {
            bubbleVisible = false
        }
        onChange?()
    }

    /// Acknowledges a specific session (e.g. from clicking a macOS system notification banner or UI session jump).
    func acknowledgeSession(hostHarness: HarnessKind, sessionId: String) {
        let work = { [weak self] in
            guard let self = self else { return }
            let normSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            var matchedKeys: [SessionKey] = []
            for (k, st) in self.sessions {
                if !normSid.isEmpty {
                    if k.sessionId == normSid && (st.hostHarness == hostHarness || st.harness == hostHarness) {
                        matchedKeys.append(k)
                    }
                } else if (st.hostHarness == hostHarness || st.harness == hostHarness) && !st.acknowledged {
                    matchedKeys.append(k)
                }
            }
            guard !matchedKeys.isEmpty else { return }
            for k in matchedKeys {
                self.acknowledgeOrRemoveKey(k)
            }
            self.recomputeActiveTarget()
            let cur = self.currentState
            let curIsAlert = (cur.phase.isUrgentAttention || cur.phase == .completed || cur.phase == .error) && !cur.acknowledged
            if !curIsAlert {
                self.bubbleVisible = false
            }
            self.onChange?()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func acknowledgeOrRemoveKey(_ key: SessionKey) {
        autoDismissTimers.removeValue(forKey: key)?.invalidate()
        if pinnedAlertKey == key {
            pinnedAlertKey = nil
        }
        if Self.isVirtualSessionId(key.sessionId) {
            sessions.removeValue(forKey: key)
            workingStartedAt.removeValue(forKey: key)
            if activeSessionKey == key {
                activeSessionKey = nil
            }
            return
        }
        if var st = sessions[key] {
            st.acknowledged = true
            if st.phase == .completed || st.phase == .error {
                st.phase = .idle
            }
            sessions[key] = st
        }
    }

    /// Click bubble/mascot: jumps directly to the EXACT conversation session inside `hostHarness`!
    func focusActiveHarnessApp() {
        let st = currentState
        SessionNavigator.shared.openSession(
            harness: st.harness,
            hostHarness: st.hostHarness,
            sessionId: st.sessionId,
            title: st.title,
            phase: st.phase,
            projectId: st.projectId
        )
        if st.phase == .completed || st.phase == .error || Self.isVirtualSessionId(st.sessionId) {
            dismissBubble()
        }
    }

    /// Direct jump from right-click menu to a specific session.
    func focusSpecificSession(_ st: HarnessState) {
        SessionNavigator.shared.openSession(
            harness: st.harness,
            hostHarness: st.hostHarness,
            sessionId: st.sessionId,
            title: st.title,
            phase: st.phase,
            projectId: st.projectId
        )
        acknowledgeSession(hostHarness: st.hostHarness, sessionId: st.sessionId)
    }

    /// Updates a tracked session's human-readable title in-place across persona migrations
    /// (e.g. when Codex/ZCode/Antigravity backfills a title 1s later, or when persona switched to `.glm`)
    /// without re-triggering sounds or overwriting real titles with generic placeholders.
    func updateSessionTitle(harness: HarnessKind, sessionId: String, title: String) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let normSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normSid.isEmpty, !Self.isVirtualSessionId(normSid) else { return }

            let truncated = cleanTitle.truncated(40)
            let incomingIsGeneric = Self.isGenericSessionTitle(cleanTitle)
            var didChangeVisible = false

            let matchingKeys = self.sessions.compactMap { (k, st) -> SessionKey? in
                guard k.sessionId == normSid else { return nil }
                if k.harness == harness || st.hostHarness == harness || st.harness == harness {
                    return k
                }
                return nil
            }

            for k in matchingKeys {
                guard var existing = self.sessions[k] else { continue }
                if incomingIsGeneric && !existing.title.isEmpty && !Self.isGenericSessionTitle(existing.title) {
                    continue
                }
                guard existing.title != truncated else { continue }
                existing.title = truncated
                self.sessions[k] = existing
                if self.activeSessionKey == k || self.activeHarness == existing.harness {
                    didChangeVisible = true
                }
            }

            if didChangeVisible {
                self.onChange?()
            }
        }
    }

    func ingest(_ event: PetIncomingEvent, silent: Bool = false) {
        guard let persona = HarnessKind.fromAlias(event.harness),
              let phase = TaskPhase.fromAlias(event.phase) else {
            return
        }
        let host = event.hostHarness.flatMap { HarnessKind.fromAlias($0) }
        ingest(
            harness: persona,
            hostHarness: host,
            phase: phase,
            sessionId: event.sessionId ?? "",
            title: event.title ?? "",
            detail: event.detail ?? "",
            eventId: event.eventId,
            projectId: event.projectId,
            isSubagent: event.isSubagent ?? false,
            isProgressUpdate: event.isProgressUpdate ?? false,
            replacesSessionIds: event.replacesSessionIds ?? [],
            silent: silent
        )
    }

    func ingest(
        harness: HarnessKind,
        hostHarness: HarnessKind? = nil,
        phase: TaskPhase,
        sessionId: String = "",
        title: String = "",
        detail: String = "",
        eventId: String? = nil,
        projectId: String? = nil,
        isSubagent: Bool = false,
        isProgressUpdate: Bool = false,
        replacesSessionIds: [String] = [],
        silent: Bool = false
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.ingestOnMain(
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
                replacesSessionIds: replacesSessionIds,
                silent: silent
            )
        }
    }

    private func ingestOnMain(
        harness: HarnessKind,
        hostHarness: HarnessKind?,
        phase: TaskPhase,
        sessionId: String,
        title: String,
        detail: String,
        eventId: String?,
        projectId: String?,
        isSubagent: Bool,
        isProgressUpdate: Bool,
        replacesSessionIds: [String],
        silent: Bool
    ) {
        let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normSid = trimmedSid.isEmpty ? "default" : trimmedSid
        let isVirtual = Self.isVirtualSessionId(normSid)
        let effectiveHost = resolveHostHarness(persona: harness, explicitHost: hostHarness, sessionId: normSid, isVirtual: isVirtual)

        let subagentIdentity = "\(effectiveHost.rawValue):\(normSid)"
        if !isSubagent && !isVirtual {
            rememberTopLevelKey(subagentIdentity)
            knownSubagentKeys.remove(subagentIdentity)
        } else if isSubagent && !isVirtual {
            // Never permanently blacklist or delete a known main/top-level session when an in-file sidechain
            // record (e.g. Claude Code `isSidechain: true` inside the main `<uuid>.jsonl`) shares its sessionId!
            if knownTopLevelKeys.contains(subagentIdentity) {
                if settings.muteSubagents {
                    return
                }
            } else {
                rememberSubagentKey(subagentIdentity)
                if settings.muteSubagents {
                    removeSessionsMatching(hostHarness: effectiveHost, sessionId: normSid)
                    return
                }
            }
        }
        let effectiveIsSubagent = isSubagent || (!isVirtual && !knownTopLevelKeys.contains(subagentIdentity) && knownSubagentKeys.contains(subagentIdentity))
        if effectiveIsSubagent && settings.muteSubagents {
            return
        }

        if let eid = eventId, !eid.isEmpty {
            if seenEventIds.contains(eid) { return }
            seenEventIds.insert(eid)
            seenEventOrder.append(eid)
            if seenEventOrder.count > 800 {
                let dropCount = 250
                for old in seenEventOrder.prefix(dropCount) {
                    seenEventIds.remove(old)
                }
                seenEventOrder.removeFirst(dropCount)
            }
        }

        let key = SessionKey(harness: harness, sessionId: normSid)
        let now = Date()
        let cooldownKey = "\(effectiveHost.rawValue):\(normSid)"

        let replacedIdSet: Set<String> = Set(
            replacesSessionIds
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0 != normSid }
        )

        // Migrate/merge:
        // 1) Cross-persona sessions sharing the same `(effectiveHost, normSid)` (e.g. claude <-> glm, dsh <-> glm)
        // 2) Same-host placeholder / durable alias sessionIds (`replacesSessionIds`, e.g. `gpt-work-active` or
        //    durable `6b23a47c-...` -> ChatGPT `6b23a47b-...`, `claude-chat` -> `chat:<uuid>`, `dsh-turn-*` -> `session-*`)
        // so turn completion or ID promotion NEVER leaves an orphan `.working` entry behind!
        var prev = sessions[key]
        if !isVirtual || !replacedIdSet.isEmpty {
            let otherKeys = sessions.compactMap { (k, st) -> (SessionKey, HarnessState)? in
                guard k != key else { return nil }
                let sameHost = (st.hostHarness == effectiveHost || st.harness == effectiveHost)
                if !isVirtual && k.sessionId == normSid && sameHost {
                    return (k, st)
                }
                if !replacedIdSet.isEmpty && replacedIdSet.contains(k.sessionId) && sameHost {
                    return (k, st)
                }
                return nil
            }
            for (oldKey, oldState) in otherKeys {
                sessions.removeValue(forKey: oldKey)
                autoDismissTimers.removeValue(forKey: oldKey)?.invalidate()
                if let started = workingStartedAt.removeValue(forKey: oldKey), workingStartedAt[key] == nil {
                    workingStartedAt[key] = started
                }
                let oldCooldownKey = "\(effectiveHost.rawValue):\(oldKey.sessionId)"
                if let oldCompletedAt = lastCompletionAlertAt[oldCooldownKey] {
                    if let curAt = lastCompletionAlertAt[cooldownKey] {
                        if oldCompletedAt > curAt { lastCompletionAlertAt[cooldownKey] = oldCompletedAt }
                    } else {
                        lastCompletionAlertAt[cooldownKey] = oldCompletedAt
                    }
                }
                if pinnedAlertKey == oldKey {
                    pinnedAlertKey = key
                }
                if activeSessionKey == oldKey {
                    activeSessionKey = key
                }
                if prev == nil || oldState.updatedAt > (prev?.updatedAt ?? .distantPast) {
                    prev = oldState
                }
            }
        }

        let resolvedPrev: HarnessState = {
            if var p = prev {
                p.harness = harness
                p.hostHarness = effectiveHost
                return p
            }
            return HarnessState(harness: harness, hostHarness: effectiveHost, sessionId: normSid)
        }()

        if phase == .idle && resolvedPrev.phase == .idle {
            return
        }

        // Drop late out-of-order mid-turn tool progress events (e.g. delayed `PostToolUse` hook subprocess)
        // arriving shortly after a turn already transitioned to `.completed` / `.error` / `.idle`,
        // while still allowing genuine new turn-start events (`isProgressUpdate == false`) immediately
        // and allowing mid-turn pickup on sessions that haven't just finished.
        if phase == .working && isProgressUpdate && !isVirtual {
            let justFinishedState = (resolvedPrev.phase == .completed || resolvedPrev.phase == .error)
                && (!resolvedPrev.acknowledged || now.timeIntervalSince(resolvedPrev.updatedAt) < 4.5)
            let inRecentCooldown: Bool = {
                guard let lastDoneAt = lastCompletionAlertAt[cooldownKey] else { return false }
                return now.timeIntervalSince(lastDoneAt) < 4.5
            }()
            if justFinishedState || (inRecentCooldown && resolvedPrev.phase == .idle) {
                return
            }
        }

        let inCompletionCooldown: Bool = {
            guard (phase == .completed || phase == .error), !isVirtual,
                  let lastAt = lastCompletionAlertAt[cooldownKey] else {
                return false
            }
            return now.timeIntervalSince(lastAt) < 6.0
        }()

        // If a second completion event arrives within the 6s cooldown AFTER the user already dismissed
        // the first completion (phase == .idle && acknowledged), only backfill non-generic title/projectId
        // without re-popping the dismissed bubble!
        if inCompletionCooldown && resolvedPrev.phase == .idle && resolvedPrev.acknowledged {
            var enriched = resolvedPrev
            enriched.title = mergeSessionTitle(existing: resolvedPrev.title, incoming: title)
            if let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty {
                enriched.projectId = pid
            }
            if enriched != resolvedPrev {
                sessions[key] = enriched
            }
            return
        }

        let newlyStartedWorking = (phase == .working && resolvedPrev.phase != .working)
        if newlyStartedWorking {
            workingStartedAt[key] = now
        } else if phase != .working {
            workingStartedAt.removeValue(forKey: key)
        }

        let hostRunningNow = isHarnessAppRunning(effectiveHost)
        let transitionChanged = (resolvedPrev.phase != phase) || (eventId != nil && eventId != resolvedPrev.eventId)

        var next = resolvedPrev
        next.harness = harness
        next.hostHarness = effectiveHost
        next.phase = phase
        next.sessionId = normSid
        next.title = mergeSessionTitle(existing: resolvedPrev.title, incoming: title)
        next.detail = detail.truncated(90)
        if let eid = eventId { next.eventId = eid }
        if let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty {
            next.projectId = pid
        }
        // Preserve original urgent timestamp across unchanged polling ticks so manual override isn't defeated
        if !transitionChanged && phase.isUrgentAttention && resolvedPrev.phase == phase {
            next.updatedAt = resolvedPrev.updatedAt
        } else {
            next.updatedAt = now
        }
        if inCompletionCooldown && (resolvedPrev.phase == .completed || resolvedPrev.phase == .error) {
            next.acknowledged = resolvedPrev.acknowledged
        } else {
            next.acknowledged = (phase == .idle || phase == .working)
        }
        if newlyStartedWorking {
            next.hostAppWasRunning = hostRunningNow
        } else if hostRunningNow {
            next.hostAppWasRunning = true
        }
        sessions[key] = next
        pruneOldIdleSessions()

        if transitionChanged && (phase == .completed || phase == .error) && !inCompletionCooldown && !isVirtual {
            recordCompletionCooldown(key: cooldownKey, at: now)
        }

        if !silent && transitionChanged {
            if phase.isUrgentAttention {
                let cue: SoundCue = (phase == .needsApproval) ? .approveWait : .askInput
                SoundManager.shared.play(cue, harness: harness, volume: settings.soundVolume, enabled: settings.soundEnabled)
                SoundManager.shared.sendSystemBannerIfEnabled(state: next, enabled: settings.systemBannerEnabled)
            } else if (phase == .completed || phase == .error) && !inCompletionCooldown {
                let cue: SoundCue = (phase == .error) ? .errorAlert : .taskDone
                SoundManager.shared.play(cue, harness: harness, volume: settings.soundVolume, enabled: settings.soundEnabled)
                SoundManager.shared.sendSystemBannerIfEnabled(state: next, enabled: settings.systemBannerEnabled)
            }
        }

        if phase.isUrgentAttention {
            if transitionChanged {
                pinnedAlertKey = key
            }
            autoDismissTimers.removeValue(forKey: key)?.invalidate()
        } else if phase == .completed || phase == .error {
            if urgentSessions.isEmpty && !next.acknowledged {
                let front = liveFrontmostHarness()
                let keepExistingBackgroundPin: Bool
                if let existingPin = pinnedAlertKey,
                   let existingState = sessions[existingPin],
                   (existingState.phase == .completed || existingState.phase == .error),
                   !existingState.acknowledged,
                   existingState.hostHarness != effectiveHost,
                   let front = front,
                   existingState.hostHarness != front && existingState.harness != front,
                   (effectiveHost == front || harness == front) {
                    // Preserve an unseen cross-harness background completion ahead of the already-focused app
                    keepExistingBackgroundPin = true
                } else {
                    keepExistingBackgroundPin = false
                }
                if !keepExistingBackgroundPin {
                    pinnedAlertKey = key
                }
            }
            if !inCompletionCooldown && transitionChanged && now > manualOverrideSetAt {
                manualOverrideHarness = nil
                manualOverrideSetAt = .distantPast
            }
        } else {
            autoDismissTimers.removeValue(forKey: key)?.invalidate()
            if pinnedAlertKey == key {
                pinnedAlertKey = nil
            }
            if newlyStartedWorking && now > manualOverrideSetAt && settings.backgroundWorkingOverridesClick {
                manualOverrideHarness = nil
                manualOverrideSetAt = .distantPast
            }
        }

        recomputeActiveTarget()

        if (phase == .completed || phase == .error) && !next.acknowledged {
            let front = liveFrontmostHarness()
            let isForegroundCompletion = isVirtual || (front != nil && (front == effectiveHost || front == harness))
            if isForegroundCompletion {
                // Foreground app (or virtual preview): auto-dismiss after `autoDismissCompletedSec` so it doesn't block view
                if !inCompletionCooldown || autoDismissTimers[key] == nil {
                    scheduleAutoDismissIfNeeded(for: key)
                }
            } else {
                // Background / cross-harness completion: NEVER auto-destroy an unread background notification after 22s!
                // Keep the mascot & completion bubble visible until the user clicks it, dismisses `×`, or switches to that app.
                autoDismissTimers.removeValue(forKey: key)?.invalidate()
            }
        }

        onChange?()
    }

    private func resolveHostHarness(
        persona: HarnessKind,
        explicitHost: HarnessKind?,
        sessionId: String,
        isVirtual: Bool
    ) -> HarnessKind {
        if let explicitHost = explicitHost {
            return explicitHost
        }
        guard persona == .glm, !isVirtual else {
            return persona
        }
        if sessionId.hasPrefix("session-") {
            return .dsh
        }
        if sessionId.hasPrefix("local_") || sessionId.hasPrefix("chat:") {
            return .claude
        }
        if let existing = sessions.values.first(where: {
            $0.sessionId == sessionId && ($0.hostHarness == .claude || $0.hostHarness == .dsh)
        }) {
            return existing.hostHarness
        }
        return .glm
    }

    private func mergeSessionTitle(existing: String, incoming: String) -> String {
        let trimmedIncoming = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIncoming.isEmpty else { return existing }
        if !existing.isEmpty && !Self.isGenericSessionTitle(existing) && Self.isGenericSessionTitle(trimmedIncoming) {
            return existing
        }
        return trimmedIncoming.truncated(40)
    }

    private func rememberTopLevelKey(_ key: String) {
        guard !knownTopLevelKeys.contains(key) else { return }
        knownTopLevelKeys.insert(key)
        knownTopLevelOrder.append(key)
        if knownTopLevelOrder.count > 1000 {
            let dropCount = 300
            for old in knownTopLevelOrder.prefix(dropCount) {
                knownTopLevelKeys.remove(old)
            }
            knownTopLevelOrder.removeFirst(dropCount)
        }
    }

    private func rememberSubagentKey(_ key: String) {
        guard !knownSubagentKeys.contains(key) else { return }
        knownSubagentKeys.insert(key)
        knownSubagentOrder.append(key)
        if knownSubagentOrder.count > 1000 {
            let dropCount = 300
            for old in knownSubagentOrder.prefix(dropCount) {
                knownSubagentKeys.remove(old)
            }
            knownSubagentOrder.removeFirst(dropCount)
        }
    }

    private func removeSessionsMatching(hostHarness: HarnessKind, sessionId: String) {
        let keys = sessions.compactMap { (k, st) -> SessionKey? in
            (k.sessionId == sessionId && (st.hostHarness == hostHarness || st.harness == hostHarness)) ? k : nil
        }
        guard !keys.isEmpty else { return }
        for k in keys {
            autoDismissTimers.removeValue(forKey: k)?.invalidate()
            workingStartedAt.removeValue(forKey: k)
            sessions.removeValue(forKey: k)
            if pinnedAlertKey == k { pinnedAlertKey = nil }
            if activeSessionKey == k { activeSessionKey = nil }
        }
        recomputeActiveTarget()
        onChange?()
    }

    private func recordCompletionCooldown(key: String, at date: Date) {
        lastCompletionAlertAt[key] = date
        if lastCompletionAlertAt.count > 500 {
            let cutoff = date.addingTimeInterval(-30)
            lastCompletionAlertAt = lastCompletionAlertAt.filter { $0.value > cutoff }
        }
    }

    private func recomputeActiveTarget() {
        let urgents = urgentSessions

        // Manual right-click selection stays active unless a NEWER urgent session arrived after manualOverrideSetAt!
        if let manual = manualOverrideHarness {
            let newerUrgents = urgents.filter { $0.updatedAt > manualOverrideSetAt }
            if !newerUrgents.isEmpty {
                manualOverrideHarness = nil
                manualOverrideSetAt = .distantPast
            } else {
                activeHarness = manual
                if let top = topSession(for: manual) {
                    activeSessionKey = SessionKey(harness: manual, sessionId: top.sessionId)
                } else if let key = activeSessionKey, let st = sessions[key], st.harness == manual, !st.acknowledged {
                    activeSessionKey = key
                } else {
                    activeSessionKey = nil
                }
                settings.lastHarness = activeHarness.rawValue
                return
            }
        }

        // Tier 1: Urgent needsInput / needsApproval sessions (HIGHEST — across all sessions & apps!)
        if !urgents.isEmpty {
            let chosen: HarnessState
            if let pinned = pinnedAlertKey,
               let match = urgents.first(where: { SessionKey(harness: $0.harness, sessionId: $0.sessionId) == pinned }) {
                chosen = match
            } else {
                chosen = urgents[0]
            }
            activeHarness = chosen.harness
            activeSessionKey = SessionKey(harness: chosen.harness, sessionId: chosen.sessionId)
            bubbleVisible = true
            settings.lastHarness = activeHarness.rawValue
            return
        }

        // Tier 2: Fresh unacknowledged completed / error session notification!
        // NOTE: Survives even when OTHER sessions inside the same app are still .working!
        let results = unackedResultSessions
        if !results.isEmpty {
            let chosen: HarnessState
            if let pinned = pinnedAlertKey,
               let match = results.first(where: { SessionKey(harness: $0.harness, sessionId: $0.sessionId) == pinned }) {
                chosen = match
            } else {
                chosen = results[0]
            }
            activeHarness = chosen.harness
            activeSessionKey = SessionKey(harness: chosen.harness, sessionId: chosen.sessionId)
            bubbleVisible = true
            settings.lastHarness = activeHarness.rawValue
            return
        }

        // Tier 3: Running sessions priority
        let workers = workingSessions
        if !workers.isEmpty {
            if settings.followMouseFocus, let focused = focusedHarness {
                if let focusedWorker = workers.first(where: { $0.hostHarness == focused || $0.harness == focused }) {
                    activeHarness = focusedWorker.harness
                    activeSessionKey = SessionKey(harness: focusedWorker.harness, sessionId: focusedWorker.sessionId)
                    bubbleVisible = false
                    settings.lastHarness = activeHarness.rawValue
                    return
                }
                let newerWorker = workers.first { s in
                    if settings.backgroundWorkingOverridesClick { return true }
                    let key = SessionKey(harness: s.harness, sessionId: s.sessionId)
                    let started = workingStartedAt[key] ?? .distantPast
                    return started > lastUserClickAt
                }
                if let topNew = newerWorker {
                    activeHarness = topNew.harness
                    activeSessionKey = SessionKey(harness: topNew.harness, sessionId: topNew.sessionId)
                    bubbleVisible = false
                    settings.lastHarness = activeHarness.rawValue
                    return
                }
                // Respect the user's clicked harness
                activeHarness = focused
                if let top = topSession(for: focused) {
                    activeSessionKey = SessionKey(harness: focused, sessionId: top.sessionId)
                } else {
                    activeSessionKey = nil
                }
                bubbleVisible = false
                settings.lastHarness = activeHarness.rawValue
                return
            } else {
                let top = workers[0]
                activeHarness = top.harness
                activeSessionKey = SessionKey(harness: top.harness, sessionId: top.sessionId)
                bubbleVisible = false
                settings.lastHarness = activeHarness.rawValue
                return
            }
        }

        // Tier 4: Clicked / activated harness app
        if settings.followMouseFocus, let focused = focusedHarness {
            activeHarness = focused
            if let top = topSession(for: focused) {
                activeSessionKey = SessionKey(harness: focused, sessionId: top.sessionId)
            } else {
                activeSessionKey = nil
            }
            bubbleVisible = false
            settings.lastHarness = activeHarness.rawValue
            return
        }

        bubbleVisible = false
    }

    private func pruneOldIdleSessions() {
        // Always purge any acknowledged/idle virtual sessions immediately
        let staleVirtualKeys = sessions.compactMap { (k, st) -> SessionKey? in
            (Self.isVirtualSessionId(k.sessionId) && (st.phase == .idle || st.acknowledged)) ? k : nil
        }
        for k in staleVirtualKeys {
            sessions.removeValue(forKey: k)
        }

        if sessions.count <= 40 { return }
        let idleKeys = sessions
            .filter { $0.value.phase == .idle }
            .sorted { $0.value.updatedAt < $1.value.updatedAt }
            .prefix(sessions.count - 30)
            .map { $0.key }
        for k in idleKeys {
            sessions.removeValue(forKey: k)
        }
    }

    /// Returns true ONLY for headless terminal CLI sessions where the GUI host app was NOT running.
    /// Never misclassifies ChatGPT (`6b...`), Codex Desktop, or Claude Desktop GUI sessions as headless CLI,
    /// so closing a GUI host app always cleans up stale `.working` / `.needsInput` / `.needsApproval` states.
    private static func isHeadlessCLISession(_ st: HarnessState) -> Bool {
        if st.hostAppWasRunning { return false }
        switch st.hostHarness {
        case .antigravity, .dsh:
            return false
        case .gpt:
            // Non-`01` UUIDs (`6b...`) are ChatGPT web/Work conversations, never standalone `codex` CLI
            return st.sessionId.hasPrefix("01")
        case .claude:
            if st.sessionId.hasPrefix("chat:") || st.sessionId.hasPrefix("local_") || st.sessionId == "claude-chat" {
                return false
            }
            return UUID(uuidString: st.sessionId) != nil
        case .glm:
            return st.sessionId.hasPrefix("sess_") || UUID(uuidString: st.sessionId) != nil
        }
    }

    private func relaxStaleWorkingStates() {
        let now = Date()
        let runningApps = NSWorkspace.shared.runningApplications
        let runningHosts = Set(HarnessKind.allCases.filter { $0.findRunningMainApp(in: runningApps) != nil })
        var changed = false

        for (key, var st) in Array(sessions) {
            let staleSec = now.timeIntervalSince(st.updatedAt)
            let appRunning = runningHosts.contains(st.hostHarness)
            if appRunning && !st.hostAppWasRunning {
                st.hostAppWasRunning = true
                sessions[key] = st
            }

            let isHeadlessCLI = Self.isHeadlessCLISession(st)

            if st.phase == .working {
                // Keep full 180s timeout for live GUI or pure headless CLI sessions;
                // apply fast 15s relaxation when a GUI host app was running and has now exited.
                let guiHostExited = st.hostAppWasRunning && !appRunning
                if staleSec > 180 || (guiHostExited && staleSec > 15) {
                    if Self.isVirtualSessionId(key.sessionId) {
                        sessions.removeValue(forKey: key)
                    } else {
                        st.phase = .idle
                        st.detail = ""
                        st.acknowledged = true
                        sessions[key] = st
                    }
                    workingStartedAt.removeValue(forKey: key)
                    if pinnedAlertKey == key { pinnedAlertKey = nil }
                    changed = true
                }
            } else if st.phase.isUrgentAttention {
                // Recover orphan .needsInput / .needsApproval GUI sessions whose hostHarness app is no longer
                // running after 30s (excluding pure headless CLI sessions and interactive sim-* previews).
                if !appRunning && staleSec > 30 && !isHeadlessCLI && !key.sessionId.hasPrefix("sim-") {
                    autoDismissTimers.removeValue(forKey: key)?.invalidate()
                    if Self.isVirtualSessionId(key.sessionId) {
                        sessions.removeValue(forKey: key)
                        if activeSessionKey == key { activeSessionKey = nil }
                    } else {
                        st.phase = .idle
                        st.detail = ""
                        st.acknowledged = true
                        sessions[key] = st
                    }
                    if pinnedAlertKey == key { pinnedAlertKey = nil }
                    changed = true
                }
            }
        }

        if changed {
            recomputeActiveTarget()
            let cur = currentState
            let curIsAlert = (cur.phase.isUrgentAttention || cur.phase == .completed || cur.phase == .error) && !cur.acknowledged
            if !curIsAlert {
                bubbleVisible = false
            }
            onChange?()
        }
    }

    private func isHarnessAppRunning(_ kind: HarnessKind) -> Bool {
        kind.findRunningMainApp() != nil
    }

    private func liveFrontmostHarness() -> HarnessKind? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if HarnessKind.isHelperProcess(
            bundleId: app.bundleIdentifier,
            name: app.localizedName,
            bundleURL: app.bundleURL,
            executableURL: app.executableURL
        ) {
            return nil
        }
        return HarnessKind.detect(
            bundleIdentifier: app.bundleIdentifier,
            localizedName: app.localizedName,
            bundleURL: app.bundleURL,
            allowHelperProcesses: false
        )
    }

    private func scheduleAutoDismissIfNeeded(for key: SessionKey) {
        autoDismissTimers.removeValue(forKey: key)?.invalidate()
        let sec = settings.autoDismissCompletedSec
        guard sec > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: sec, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.autoDismissTimers.removeValue(forKey: key)
            if let s = self.sessions[key], (s.phase == .completed || s.phase == .error) && !s.acknowledged {
                self.acknowledgeOrRemoveKey(key)
                self.recomputeActiveTarget()
                let cur = self.currentState
                let curIsAlert = (cur.phase.isUrgentAttention || cur.phase == .completed || cur.phase == .error) && !cur.acknowledged
                if !curIsAlert {
                    self.bubbleVisible = false
                }
                self.onChange?()
            }
        }
        autoDismissTimers[key] = timer
    }

    func simulateAlert(harness: HarnessKind, phase: TaskPhase) {
        let sampleTitle: String
        let sampleDetail: String
        switch harness {
        case .antigravity:
            if phase == .needsInput || phase == .needsApproval {
                sampleTitle = "Antigravity · 任务等待确认"
                sampleDetail = "有选择题需要你拍板：请选择桌宠弹窗样式方案"
            } else if phase == .completed {
                sampleTitle = "Antigravity · 代码重构完成"
                sampleDetail = "本轮任务已完成，点击气泡直达对应会话"
            } else {
                sampleTitle = "\(harness.displayName) · 进度更新"
                sampleDetail = "正在执行步骤中…"
            }
        case .dsh:
            if phase == .needsApproval || phase == .needsInput {
                sampleTitle = "\(harness.displayName) · 授权请求"
                sampleDetail = "请求批准执行终端命令，等你确认中"
            } else if phase == .completed {
                sampleTitle = "\(harness.displayName) · 回复完成"
                sampleDetail = "本轮对话已结束，点击气泡直达对应会话"
            } else {
                sampleTitle = "\(harness.displayName) · 进度更新"
                sampleDetail = "正在执行步骤中…"
            }
        case .glm:
            if phase == .needsInput || phase == .needsApproval {
                sampleTitle = "\(harness.displayName) · 等待你的确认"
                sampleDetail = "ZCode 发起了选项询问，正在等你确认下一步"
            } else if phase == .completed {
                sampleTitle = "\(harness.displayName) · 任务完成"
                sampleDetail = "本轮推理与执行已完成，点击气泡直达对应会话"
            } else {
                sampleTitle = "\(harness.displayName) · 进度更新"
                sampleDetail = "正在执行步骤中…"
            }
        case .gpt:
            if phase == .needsInput || phase == .needsApproval {
                sampleTitle = "GPT / Codex · 等待你的输入"
                sampleDetail = "Codex 发起了提问，需要你补充确认条件"
            } else if phase == .completed {
                sampleTitle = "GPT / Codex · 任务完成"
                sampleDetail = "本轮执行已全部完成，点击气泡直达对应 Thread"
            } else {
                sampleTitle = "\(harness.displayName) · 进度更新"
                sampleDetail = "正在执行步骤中…"
            }
        case .claude:
            if phase == .needsApproval || phase == .needsInput {
                sampleTitle = "\(harness.displayName) · 等待权限确认"
                sampleDetail = "Claude 正在等你批准工具执行或下一步指令"
            } else if phase == .completed {
                sampleTitle = "Claude · 任务完成"
                sampleDetail = "本轮回复已完成，点击气泡直达对应会话"
            } else {
                sampleTitle = "\(harness.displayName) · 进度更新"
                sampleDetail = "正在执行步骤中…"
            }
        }
        // Triggers ingestOnMain(..., silent: false), which plays SoundManager.shared.play(cue, harness: harness, ...)
        ingest(
            harness: harness,
            hostHarness: harness,
            phase: phase,
            sessionId: "sim-\(harness.rawValue)",
            title: sampleTitle,
            detail: sampleDetail,
            eventId: "sim-\(UUID().uuidString)",
            isSubagent: false,
            silent: false
        )
    }
}
