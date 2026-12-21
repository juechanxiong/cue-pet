import AppKit
import CoreGraphics
import Foundation

/// Tracks which of the 5 supported AI Harness apps the user clicks on or switches to.
/// Guarantees direct O(1) transitions with ZERO intermediate mascot flashes:
/// - Never fires while a CuePet menu is open (or within 350ms after closing).
/// - Never fires on rightMouseDown.
/// - Coalesces rapid macOS Space / AltTab / window-activation bursts via a single cancellable
///   DispatchWorkItem so intermediate apps are NEVER rendered.
/// - Always verifies the actual frontmostApplication after macOS settles the click.
final class AppFocusMonitor {
    static let shared = AppFocusMonitor()

    private static let systemOverlayBundleIds: Set<String> = [
        "com.apple.dock",
        "com.apple.notificationcenterui",
        "com.apple.WindowManager",
        "com.apple.wallpaper.agent",
        "com.apple.systemuiserver",
        "com.apple.universalcontrol",
    ]

    private static let systemOverlayOwnerNames: Set<String> = [
        "Dock",
        "程序坞",
        "Notification Center",
        "通知中心",
        "WindowManager",
        "Window Server",
    ]

    private var globalClickMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var pendingSwitchWorkItem: DispatchWorkItem?
    private var pendingPostClickWorkItems: [DispatchWorkItem] = []
    private var isPetMenuOpen: Bool = false
    private var suppressUntil: Date = .distantPast

    private init() {}

    func start() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self = self else { return }
            if self.isPetMenuOpen || Date() < self.suppressUntil { return }
            if let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                if let kind = self.matchRunningApp(app) {
                    self.scheduleDirectSwitch(to: kind, delay: 0.005)
                } else if self.isExternalRegularApp(app) {
                    self.scheduleLeaveHarnessApp(targetPid: app.processIdentifier, delay: 0.03)
                }
            }
        }

        // Listen to external LEFT clicks (never right-clicks, never clicks inside CuePet):
        // - leftMouseDown switches mascot focus on the very next main-queue turn (0ms delay).
        // - leftMouseUp acknowledges/dismisses completed or error bubbles for the clicked visible session
        //   (both immediately at +35ms when clicking inside an already-open session, and at +190ms/+420ms/+750ms
        //   when clicking a completed session row in the left sidebar as Electron/React updates the route).
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self = self else { return }
            if self.isPetMenuOpen || Date() < self.suppressUntil { return }
            guard let loc = CGEvent(source: nil)?.location else { return }

            if event.type == .leftMouseDown {
                guard PetStore.shared.settings.followMouseFocus else { return }
                self.pendingSwitchWorkItem?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    if self.isPetMenuOpen || Date() < self.suppressUntil { return }
                    guard let topPid = self.topmostWindowPID(at: loc),
                          let clickedApp = NSRunningApplication(processIdentifier: topPid),
                          let clickedKind = self.matchRunningApp(clickedApp) else {
                        return
                    }
                    // Switch focus immediately if already frontmost; otherwise didActivateApplication / mouseUp settles it
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == topPid {
                        PetStore.shared.userActivatedHarness(
                            clickedKind,
                            pid: topPid,
                            clickLocation: loc,
                            acknowledgeVisibleResults: false,
                            isDirectClick: true
                        )
                    }
                }
                self.pendingSwitchWorkItem = item
                DispatchQueue.main.async(execute: item)
            } else if event.type == .leftMouseUp {
                self.handleLeftMouseUp(at: loc)
            }
        }

        // Seed initial active harness from current frontmost app without wiping startup bubble
        if let front = NSWorkspace.shared.frontmostApplication,
           let kind = matchRunningApp(front) {
            PetStore.shared.userActivatedHarness(
                kind,
                pid: front.processIdentifier,
                acknowledgeVisibleResults: false
            )
        }
    }

    func stop() {
        cancelPending()
        if let mon = globalClickMonitor {
            NSEvent.removeMonitor(mon)
            globalClickMonitor = nil
        }
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
    }

    func beginMenuSession() {
        isPetMenuOpen = true
        cancelPending()
    }

    func endMenuSession() {
        isPetMenuOpen = false
        suppressUntil = Date().addingTimeInterval(0.35)
        cancelPending()
    }

    func cancelPending() {
        pendingSwitchWorkItem?.cancel()
        pendingSwitchWorkItem = nil
        cancelPostClickItems()
    }

    private func cancelPostClickItems() {
        for item in pendingPostClickWorkItems {
            item.cancel()
        }
        pendingPostClickWorkItems.removeAll()
    }

    private func handleLeftMouseUp(at releaseLoc: CGPoint) {
        cancelPostClickItems()
        let delays: [TimeInterval] = [0.035, 0.19, 0.42, 0.75]
        for (idx, delay) in delays.enumerated() {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                if self.isPetMenuOpen || Date() < self.suppressUntil { return }
                guard let topPid = self.topmostWindowPID(at: releaseLoc),
                      let clickedApp = NSRunningApplication(processIdentifier: topPid),
                      let clickedKind = self.matchRunningApp(clickedApp) else {
                    return
                }
                // Confirm macOS settled focus on this Harness app (guards against Dock icon / non-Harness overlay clicks)
                guard let front = NSWorkspace.shared.frontmostApplication,
                      let frontKind = self.matchRunningApp(front),
                      frontKind == clickedKind else {
                    return
                }

                if idx == 0 {
                    if PetStore.shared.settings.followMouseFocus {
                        PetStore.shared.userActivatedHarness(
                            clickedKind,
                            pid: topPid,
                            clickLocation: releaseLoc,
                            acknowledgeVisibleResults: true,
                            isDirectClick: true
                        )
                    } else if PetStore.shared.hasUnacknowledgedResult(for: clickedKind) {
                        PetStore.shared.acknowledgeVisibleSessionsForHost(
                            clickedKind,
                            pid: topPid,
                            clickLocation: releaseLoc,
                            isDirectClick: true
                        )
                    }
                } else if PetStore.shared.hasUnacknowledgedResult(for: clickedKind) {
                    PetStore.shared.acknowledgeVisibleSessionsForHost(
                        clickedKind,
                        pid: topPid,
                        clickLocation: releaseLoc,
                        isDirectClick: true
                    )
                }
            }
            pendingPostClickWorkItems.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func scheduleDirectSwitch(to targetKind: HarnessKind, delay: TimeInterval) {
        pendingSwitchWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.isPetMenuOpen || Date() < self.suppressUntil { return }
            // Re-verify frontmost app right before committing so stale intermediate activations are dropped
            if let front = NSWorkspace.shared.frontmostApplication,
               let actualKind = self.matchRunningApp(front),
               actualKind == targetKind {
                if PetStore.shared.settings.followMouseFocus {
                    PetStore.shared.userActivatedHarness(
                        actualKind,
                        pid: front.processIdentifier,
                        clickLocation: nil,
                        acknowledgeVisibleResults: true,
                        isDirectClick: false
                    )
                } else if PetStore.shared.hasUnacknowledgedResult(for: actualKind) {
                    PetStore.shared.acknowledgeVisibleSessionsForHost(
                        actualKind,
                        pid: front.processIdentifier,
                        clickLocation: nil,
                        isDirectClick: false
                    )
                }
            }
        }
        pendingSwitchWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Returns the owner PID of the TOPMOST visible real window (`layer >= 0`, excluding CuePet itself
    /// and macOS full-screen pass-through desktop/notification/dock canvases) at `loc`.
    private func topmostWindowPID(at loc: CGPoint) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let screenSizes = NSScreen.screens.map(\.frame.size)
        for w in list {
            let layer = w[kCGWindowLayer as String] as? Int ?? -1
            if layer < 0 { continue }
            let alpha = w[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha <= 0.01 { continue }
            guard let wPid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  wPid != ownPid,
                  let boundsDict = w[kCGWindowBounds as String] as? [String: Any],
                  let x = (boundsDict["X"] as? NSNumber)?.doubleValue,
                  let y = (boundsDict["Y"] as? NSNumber)?.doubleValue,
                  let width = (boundsDict["Width"] as? NSNumber)?.doubleValue,
                  let height = (boundsDict["Height"] as? NSNumber)?.doubleValue,
                  width >= 40, height >= 22 else {
                continue
            }
            if layer == 0 && (width < 80 || height < 80) { continue }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            guard rect.contains(loc) else { continue }
            if layer > 0 {
                let ownerName = w[kCGWindowOwnerName as String] as? String ?? ""
                if isSystemPassThroughOverlay(pid: wPid, ownerName: ownerName, rect: rect, screenSizes: screenSizes) {
                    continue
                }
            }
            return wPid
        }
        return nil
    }

    /// Filters out macOS `layer > 0` full-screen pass-through container canvases (such as `Dock` at `layer=20`
    /// and `Notification Center` at `layer=21`, both `alpha=1.0` covering the entire display) while preserving
    /// real floating system UI like Menu Bar (`height <= 60`), `SecurityAgent`, and Spotlight popups.
    private func isSystemPassThroughOverlay(
        pid: pid_t,
        ownerName: String,
        rect: CGRect,
        screenSizes: [CGSize]
    ) -> Bool {
        if rect.height <= 60 {
            return false
        }
        let coversScreen = screenSizes.contains { sz in
            sz.width > 0 && sz.height > 0
                && rect.width >= sz.width * 0.85
                && rect.height >= sz.height * 0.85
        } || (rect.width >= 1200 && rect.height >= 800)

        let app = NSRunningApplication(processIdentifier: pid)
        if let bid = app?.bundleIdentifier, Self.systemOverlayBundleIds.contains(bid) {
            return coversScreen || rect.height >= 400
        }
        if Self.systemOverlayOwnerNames.contains(ownerName) {
            return coversScreen || rect.height >= 400
        }
        if coversScreen && app?.activationPolicy != .regular {
            return true
        }
        return false
    }

    private func scheduleLeaveHarnessApp(targetPid: pid_t, delay: TimeInterval) {
        pendingSwitchWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.isPetMenuOpen || Date() < self.suppressUntil { return }
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier == targetPid,
                  self.matchRunningApp(front) == nil,
                  self.isExternalRegularApp(front) else {
                return
            }
            if PetStore.shared.settings.followMouseFocus {
                PetStore.shared.userDeactivatedHarnessApps()
            }
        }
        pendingSwitchWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func isExternalRegularApp(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated,
              app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return false
        }
        if let bid = app.bundleIdentifier, Self.systemOverlayBundleIds.contains(bid) {
            return false
        }
        return true
    }

    private func matchRunningApp(_ app: NSRunningApplication) -> HarnessKind? {
        guard !app.isTerminated else { return nil }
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
}
