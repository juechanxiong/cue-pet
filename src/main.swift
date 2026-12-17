import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: PetWindowController?
    private let appFocusMonitor = AppFocusMonitor.shared
    private let eventFileMonitor = EventFileMonitor()
    private let antigravityMonitor = AntigravityMonitor()
    private let dshMonitor = DSHMonitor()
    private let zcodeMonitor = ZCodeMonitor()
    private let codexMonitor = CodexMonitor()
    private let claudeMonitor = ClaudeMonitor()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure only a single running instance
        if let myBundleId = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: myBundleId)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            for other in others {
                other.terminate()
            }
        }

        // Configure clickable macOS notification banners & log Accessibility status on launch
        SoundManager.shared.configureNotifications()
        _ = SpriteManager.shared
        LaunchAgentHelper.migrateLegacyPlistIfNeeded()
        SessionNavigator.shared.logStartupStatus()

        let wc = PetWindowController()
        self.windowController = wc
        wc.show()

        // Start mouse/window focus tracker + all 5 harness monitors + instant hook event bus
        appFocusMonitor.start()
        eventFileMonitor.start()
        antigravityMonitor.start()
        dshMonitor.start()
        zcodeMonitor.start()
        codexMonitor.start()
        claudeMonitor.start()

        // Show a clean 6-second startup ready greeting so user immediately sees the pet
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let initial = PetStore.shared.focusedHarness ?? .antigravity
            PetStore.shared.ingest(
                harness: initial,
                phase: .completed,
                sessionId: "startup-ready",
                title: "CuePet 已就绪",
                detail: "支持鼠标聚焦切换 · 后台运行/需输入自动高优接管",
                eventId: "startup-\(Int(Date().timeIntervalSince1970))",
                silent: true
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                let st = PetStore.shared.currentState
                if st.sessionId == "startup-ready" {
                    PetStore.shared.dismissBubble()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        appFocusMonitor.stop()
        eventFileMonitor.stop()
        antigravityMonitor.stop()
        dshMonitor.stop()
        zcodeMonitor.stop()
        codexMonitor.stop()
        claudeMonitor.stop()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
