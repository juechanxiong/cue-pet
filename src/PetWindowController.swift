import AppKit
import Foundation
import ServiceManagement
import UniformTypeIdentifiers

final class PetPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class PetWindowController: NSObject {
    private static let defaultCornerInset: CGFloat = 6

    private let panel: PetPanel
    private let canvasView: SpriteCanvasView
    private let statusItem: NSStatusItem

    /// Screen-space anchor of the mascot's outer edge (bottom-right when right-aligned, bottom-left when snappedLeft)
    /// so dynamically shrinking/expanding the window for bubbles NEVER shifts the mascot a single pixel!
    private var anchorX: CGFloat = 0
    private var anchorBottomY: CGFloat = 0
    private var hasAnchor: Bool = false
    private var isMenuOpen: Bool = false
    private var globalMoveMonitor: Any?
    private var localMoveMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private lazy var statusBarIconImage: NSImage? = {
        let raw = NSImage(named: "AppIcon") ?? NSApp.applicationIconImage
        guard let icon = raw?.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 18, height: 18)
        icon.isTemplate = false
        return icon
    }()

    override init() {
        let canvas = SpriteCanvasView(frame: NSRect(origin: .zero, size: NSSize(width: 96, height: 124)))
        let initialSize = canvas.requiredPanelSize()
        canvas.frame = NSRect(origin: .zero, size: initialSize)

        let initialOrigin: NSPoint
        if let vf = Self.activeTargetScreen()?.visibleFrame {
            initialOrigin = NSPoint(
                x: round(max(vf.minX, vf.maxX - initialSize.width - Self.defaultCornerInset)),
                y: round(vf.minY + Self.defaultCornerInset)
            )
        } else {
            initialOrigin = .zero
        }
        let initialRect = NSRect(origin: initialOrigin, size: initialSize)
        self.panel = PetPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.canvasView = canvas
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = true
        canvasView.autoresizingMask = [.width, .height]
        panel.contentView = canvasView

        canvasView.onDragFinished = { [weak self] in self?.handleDragFinished() }
        canvasView.onBubbleClicked = { [weak self] in self?.handleBubbleClick() }
        canvasView.onDismissClicked = { PetStore.shared.dismissBubble() }
        canvasView.onCycleUrgentClicked = { [weak self] in self?.cycleUrgent() }
        canvasView.onMascotClicked = { [weak self] in self?.handleMascotClick() }
        canvasView.onRequestContextMenu = { [weak self] event in self?.showContextMenu(event: event) }
        canvasView.onSpritesReloaded = { [weak self] in
            guard let self = self else { return }
            self.resizePanelTightToContent(allowShrink: true)
            self.updateMousePassthroughForCurrentCursor()
        }
        canvasView.onTransitionSettled = { [weak self] in
            guard let self = self else { return }
            self.resizePanelTightToContent(allowShrink: true)
            self.updateMousePassthroughForCurrentCursor()
        }

        setupStatusItem()
        restoreWindowPosition()
        installCutoutMouseMonitors()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.restoreWindowPosition()
        }

        PetStore.shared.onChange = { [weak self] in
            DispatchQueue.main.async {
                self?.syncUI()
            }
        }
        syncUI()
    }

    deinit {
        if let m = globalMoveMonitor { NSEvent.removeMonitor(m) }
        if let m = localMoveMonitor { NSEvent.removeMonitor(m) }
        if let obs = screenObserver { NotificationCenter.default.removeObserver(obs) }
    }

    // MARK: - Multi-Monitor & Offscreen-Virtual-Safe Screen Resolution

    /// Excludes background offscreen virtual displays (such as 夸克网盘's `QuarkVirtual` at `(-1344, -1008)`)
    /// so transient focus on an offscreen virtual window (e.g. `SecurityAgent` or background webviews)
    /// can NEVER hijack `NSScreen.main` or clamp the desktop pet into `(0, minY)` bottom-left!
    private static func isOffscreenVirtualScreen(_ screen: NSScreen) -> Bool {
        let name = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.contains("quarkvirtual")
    }

    private static func usableScreens() -> [NSScreen] {
        let all = NSScreen.screens
        let filtered = all.filter { !isOffscreenVirtualScreen($0) }
        return filtered.isEmpty ? all : filtered
    }

    private static func activeTargetScreen(fallbackPanelScreen: NSScreen? = nil) -> NSScreen? {
        let candidates = usableScreens()
        if let main = NSScreen.main, !isOffscreenVirtualScreen(main) {
            return main
        }
        let mouse = NSEvent.mouseLocation
        if let mouseScreen = candidates.first(where: { NSMouseInRect(mouse, $0.frame, false) || $0.frame.contains(mouse) }) {
            return mouseScreen
        }
        if let ps = fallbackPanelScreen, !isOffscreenVirtualScreen(ps) {
            return ps
        }
        return candidates.first
    }

    /// Finds the connected usable screen that genuinely owns `anchor` (`NSPoint(x: anchorX, y: anchorBottomY)`).
    /// Checks directional mascot body containment first so adjacent monitors sharing an edge (e.g. `x = 0` or `x = 1710`)
    /// never steal each other's edge-snapped anchor via the 24pt boundary tolerance.
    private static func screenContainingAnchor(
        _ anchor: NSPoint,
        snappedLeft: Bool,
        expectedPanelSize: NSSize? = nil,
        useVisibleFrameForTolerance: Bool = true
    ) -> NSScreen? {
        let screens = usableScreens()
        guard !screens.isEmpty else { return nil }

        let halfW = min((expectedPanelSize?.width ?? 120) * 0.5, 36)
        let halfH = min((expectedPanelSize?.height ?? 140) * 0.5, 24)
        let bodyPoint = NSPoint(
            x: snappedLeft ? (anchor.x + halfW) : (anchor.x - halfW),
            y: anchor.y + halfH
        )

        // Pass 1: Anchor within 24pt tolerance AND mascot interior strictly inside that screen
        if let exactBody = screens.first(where: { screen in
            let ref = useVisibleFrameForTolerance ? screen.visibleFrame : screen.frame
            return ref.insetBy(dx: -24, dy: -24).contains(anchor)
                && (screen.visibleFrame.contains(bodyPoint) || screen.frame.contains(bodyPoint))
        }) {
            return exactBody
        }

        // Pass 2: Strict containment of the anchor point itself
        if let exactAnchor = screens.first(where: { $0.visibleFrame.contains(anchor) })
            ?? screens.first(where: { $0.frame.contains(anchor) }) {
            return exactAnchor
        }

        // Pass 3: 24pt boundary tolerance (e.g. slight Dock height / scaling shift on a non-adjacent outer edge)
        let tolerantMatches = screens.filter { screen in
            let ref = useVisibleFrameForTolerance ? screen.visibleFrame : screen.frame
            return ref.insetBy(dx: -24, dy: -24).contains(anchor)
        }
        if tolerantMatches.count <= 1 {
            return tolerantMatches.first
        }
        return tolerantMatches.min { a, b in
            squaredDistance(from: bodyPoint, to: a.visibleFrame) < squaredDistance(from: bodyPoint, to: b.visibleFrame)
        }
    }

    private static func squaredDistance(from p: NSPoint, to rect: NSRect) -> CGFloat {
        let cx = max(rect.minX, min(rect.maxX, p.x))
        let cy = max(rect.minY, min(rect.maxY, p.y))
        let dx = p.x - cx
        let dy = p.y - cy
        return dx * dx + dy * dy
    }

    /// True pixel-level cutout hit-testing: passes ALL mouse events (clicks, drags, hovers, scroll wheel)
    /// straight through to underlying apps whenever the cursor is over ANY transparent pixel —
    /// even inside the tight character bounding box or beside an open notification bubble!
    private func installCutoutMouseMonitors() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        globalMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.updateMousePassthroughForCurrentCursor()
        }
        localMoveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.updateMousePassthroughForCurrentCursor()
            return event
        }
    }

    private func updateMousePassthroughForCurrentCursor() {
        if canvasView.isDraggingMascot || isMenuOpen {
            if panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = false
            }
            return
        }
        let mouse = NSEvent.mouseLocation
        let frame = panel.frame
        if !frame.insetBy(dx: -18, dy: -18).contains(mouse)
            && !canvasView.hoverClose
            && !canvasView.hoverBubble {
            if !panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = true
            }
            return
        }
        guard frame.contains(mouse) else {
            if !panel.ignoresMouseEvents {
                panel.ignoresMouseEvents = true
            }
            if canvasView.hoverClose || canvasView.hoverBubble {
                canvasView.updateHover(atViewPoint: nil)
            }
            return
        }
        let viewPoint = NSPoint(x: mouse.x - frame.minX, y: mouse.y - frame.minY)
        let interactive = canvasView.isInteractiveAt(viewPoint: viewPoint)
        if panel.ignoresMouseEvents == interactive {
            panel.ignoresMouseEvents = !interactive
        }
        canvasView.updateHover(atViewPoint: interactive ? viewPoint : nil)
    }

    func show() {
        panel.orderFrontRegardless()
    }

    private func setupStatusItem() {
        if let btn = statusItem.button {
            if let icon = statusBarIconImage {
                btn.image = icon
            }
            btn.imagePosition = .imageLeading
            btn.imageScaling = .scaleProportionallyUpOrDown
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
        }
        updateStatusBarTitle()
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        isMenuOpen = true
        AppFocusMonitor.shared.beginMenuSession()
        let menu = buildMenu()
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
        AppFocusMonitor.shared.endMenuSession()
        isMenuOpen = false
        updateMousePassthroughForCurrentCursor()
    }

    private func updateStatusBarTitle() {
        guard let btn = statusItem.button else { return }
        if btn.image == nil, let icon = statusBarIconImage {
            btn.image = icon
        }
        btn.imagePosition = .imageLeading
        btn.imageScaling = .scaleProportionallyUpOrDown

        let store = PetStore.shared
        let urgents = store.urgentHarnesses
        let st = store.currentState
        if !urgents.isEmpty {
            btn.title = " 🟠 \(st.harness.shortName)"
        } else if st.phase == .completed {
            btn.title = " 🟢 \(st.harness.shortName)"
        } else if st.phase == .working {
            btn.title = " 🔵 \(st.harness.shortName)"
        } else if st.phase == .error {
            btn.title = " 🔴 \(st.harness.shortName)"
        } else {
            btn.title = " CuePet"
        }
        btn.toolTip = "CuePet · AI 任务进度通知桌宠（Antigravity / DSH / GLM / GPT / Claude）"
    }

    private func syncUI() {
        canvasView.prepareTransitionForCurrentState()
        resizePanelTightToContent(allowShrink: !canvasView.isAnimatingTransition)
        canvasView.needsDisplay = true
        updateStatusBarTitle()
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
        updateMousePassthroughForCurrentCursor()
    }

    /// Dynamically sizes the NSPanel to fit the active accessory while keeping the mascot slot
    /// 100% pixel-locked at the exact same screen coordinates across all 5 mascots & task phases.
    /// - Expands immediately with `display: true` (zero blank frame) when a pill or bubble appears.
    /// - Defers shrinking (`allowShrink = false`) while an outgoing pill/bubble or mascot morph is fading out
    ///   so the outgoing frame is NEVER clipped or popped mid-transition!
    private func resizePanelTightToContent(allowShrink: Bool = true) {
        guard hasAnchor else { return }
        let required = canvasView.requiredPanelSize()
        let curSize = panel.frame.size
        let targetSize: NSSize
        if allowShrink || curSize.width < 10 || curSize.height < 10 {
            targetSize = required
        } else {
            targetSize = NSSize(
                width: max(curSize.width, required.width),
                height: max(curSize.height, required.height)
            )
        }

        let snappedLeft = PetStore.shared.settings.snappedLeft
        var newX = snappedLeft ? anchorX : (anchorX - targetSize.width)
        var newY = anchorBottomY

        let anchorPoint = NSPoint(x: anchorX, y: anchorBottomY)
        let targetScreen = Self.screenContainingAnchor(
            anchorPoint,
            snappedLeft: snappedLeft,
            expectedPanelSize: targetSize,
            useVisibleFrameForTolerance: false
        ) ?? Self.activeTargetScreen(fallbackPanelScreen: panel.screen)

        if let screen = targetScreen {
            let vf = screen.visibleFrame
            newX = max(vf.minX, min(vf.maxX - targetSize.width, newX))
            newY = max(vf.minY, min(vf.maxY - targetSize.height, newY))
        }

        let newFrame = NSRect(x: round(newX), y: round(newY), width: targetSize.width, height: targetSize.height)
        if abs(panel.frame.width - newFrame.width) > 0.5
            || abs(panel.frame.height - newFrame.height) > 0.5
            || abs(panel.frame.origin.x - newFrame.origin.x) > 0.5
            || abs(panel.frame.origin.y - newFrame.origin.y) > 0.5 {
            panel.setFrame(newFrame, display: true)
            if canvasView.frame.size != newFrame.size {
                canvasView.frame = NSRect(origin: .zero, size: newFrame.size)
            }
            canvasView.recomputeLayout()
        }
    }

    private func openSessionFromUI(_ state: HarnessState, dismissCompletedBubble: Bool) {
        SessionNavigator.shared.openSession(
            harness: state.harness,
            hostHarness: state.hostHarness,
            sessionId: state.sessionId,
            title: state.title,
            phase: state.phase,
            projectId: state.projectId
        )
        if PetStore.isVirtualSessionId(state.sessionId) {
            if dismissCompletedBubble && PetStore.shared.bubbleVisible {
                PetStore.shared.dismissBubble()
            }
            return
        }
        if state.phase == .completed || state.phase == .error {
            PetStore.shared.acknowledgeSession(hostHarness: state.hostHarness, sessionId: state.sessionId)
            if dismissCompletedBubble && PetStore.shared.bubbleVisible {
                let cur = PetStore.shared.currentState
                if cur.sessionId == state.sessionId && cur.hostHarness == state.hostHarness {
                    PetStore.shared.dismissBubble()
                }
            }
        }
    }

    private func handleBubbleClick() {
        openSessionFromUI(PetStore.shared.currentState, dismissCompletedBubble: true)
    }

    private func handleMascotClick() {
        let store = PetStore.shared
        let st = store.currentState
        if store.bubbleVisible {
            openSessionFromUI(st, dismissCompletedBubble: true)
        } else if st.phase == .idle {
            // Click idle pet: jump straight to active host harness app / session
            openSessionFromUI(st, dismissCompletedBubble: false)
        } else {
            store.selectHarnessManually(store.activeHarness, showBubble: true)
        }
    }

    private func cycleUrgent() {
        PetStore.shared.cycleNextAlertSession()
    }

    private func applyDefaultBottomRightPosition(on screen: NSScreen, persistSettings: Bool) {
        let vf = screen.visibleFrame
        let targetSize = canvasView.requiredPanelSize()
        anchorX = vf.maxX - Self.defaultCornerInset
        anchorBottomY = vf.minY + Self.defaultCornerInset
        hasAnchor = true

        let finalX = round(max(vf.minX, min(vf.maxX - targetSize.width, anchorX - targetSize.width)))
        let finalY = round(max(vf.minY, min(vf.maxY - targetSize.height, anchorBottomY)))

        if persistSettings || PetStore.shared.settings.snappedLeft {
            let savedAnchorX = Double(anchorX)
            let savedAnchorY = Double(anchorBottomY)
            let savedOffsetX = Double(max(0, vf.maxX - anchorX))
            let savedOffsetY = Double(max(0, anchorBottomY - vf.minY))
            let savedScreenW = Double(vf.width)
            let savedScreenH = Double(vf.height)
            PetStore.shared.updateSettings { s in
                s.snappedLeft = false
                s.anchorX = savedAnchorX
                s.anchorY = savedAnchorY
                s.windowX = Double(finalX)
                s.windowY = Double(finalY)
                s.edgeOffsetX = savedOffsetX
                s.edgeOffsetY = savedOffsetY
                s.anchorScreenWidth = savedScreenW
                s.anchorScreenHeight = savedScreenH
            }
        }

        resizePanelTightToContent(allowShrink: true)
        canvasView.needsDisplay = true
        updateMousePassthroughForCurrentCursor()
    }

    private func restoreWindowPosition() {
        let s = PetStore.shared.settings
        guard let fallbackScreen = Self.activeTargetScreen(fallbackPanelScreen: panel.screen) else { return }
        let pad = SpriteCanvasView.mascotMargin
        let compactWidth = canvasView.unifiedSlotWidth(forPetHeight: s.petSize) + pad * 2
        let compactHeight = s.petSize + pad * 2
        let compactSize = NSSize(width: compactWidth, height: compactHeight)

        let rawSavedPoint: NSPoint?
        if let savedAnchorX = s.anchorX, let savedAnchorY = s.anchorY {
            rawSavedPoint = NSPoint(x: CGFloat(savedAnchorX), y: CGFloat(savedAnchorY))
        } else if let savedX = s.windowX, let savedY = s.windowY {
            // One-time migration from legacy fixed 310pt-wide panel origin
            let legacyWidth: CGFloat = 310
            let rawAnchorX: CGFloat = s.snappedLeft ? CGFloat(savedX) : (CGFloat(savedX) + legacyWidth)
            rawSavedPoint = NSPoint(x: rawAnchorX, y: CGFloat(savedY))
        } else {
            rawSavedPoint = nil
        }

        guard let savedPoint = rawSavedPoint else {
            // Default snug bottom-right corner
            applyDefaultBottomRightPosition(on: fallbackScreen, persistSettings: false)
            return
        }

        // Check if any currently connected usable screen contains the saved point (within visibleFrame +/- 24pt)
        guard let matchedScreen = Self.screenContainingAnchor(
            savedPoint,
            snappedLeft: s.snappedLeft,
            expectedPanelSize: compactSize,
            useVisibleFrameForTolerance: true
        ) else {
            // External monitor unplugged/rearranged or offscreen: reset smoothly to snug bottom-right corner
            applyDefaultBottomRightPosition(on: fallbackScreen, persistSettings: true)
            return
        }

        let vf = matchedScreen.visibleFrame
        let candidateAnchorX: CGFloat
        if let offX = s.edgeOffsetX {
            let clampedOffX = CGFloat(max(0, offX))
            candidateAnchorX = s.snappedLeft ? (vf.minX + clampedOffX) : (vf.maxX - clampedOffX)
        } else if !s.snappedLeft,
                  let prevW = s.anchorScreenWidth,
                  prevW > 0,
                  abs(CGFloat(prevW) - vf.width) > 1.0 {
            candidateAnchorX = vf.maxX - Self.defaultCornerInset
        } else {
            candidateAnchorX = savedPoint.x
        }

        let candidateAnchorY: CGFloat
        if let offY = s.edgeOffsetY, offY <= 96 {
            candidateAnchorY = vf.minY + CGFloat(max(0, offY))
        } else {
            candidateAnchorY = savedPoint.y
        }

        // Never allow a right-aligned (!snappedLeft) pet to clamp onto a left edge (vf.minX)!
        if !s.snappedLeft && (candidateAnchorX - compactWidth) < (vf.minX - 8) {
            applyDefaultBottomRightPosition(on: fallbackScreen, persistSettings: true)
            return
        }

        if s.snappedLeft {
            anchorX = max(vf.minX, min(vf.maxX - compactWidth, candidateAnchorX))
        } else {
            let minRightAnchor = min(vf.maxX, vf.minX + compactWidth)
            anchorX = max(minRightAnchor, min(vf.maxX, candidateAnchorX))
        }
        anchorBottomY = max(vf.minY, min(vf.maxY - compactHeight, candidateAnchorY))
        hasAnchor = true
        resizePanelTightToContent()
    }

    private func handleDragFinished() {
        let curFrame = panel.frame
        let dragMid = NSPoint(x: curFrame.midX, y: curFrame.midY)
        let nonVirtualPanelScreen = panel.screen.flatMap { Self.isOffscreenVirtualScreen($0) ? nil : $0 }
        guard let screen = Self.usableScreens().first(where: { $0.frame.contains(dragMid) })
            ?? nonVirtualPanelScreen
            ?? Self.activeTargetScreen() else { return }
        let vf = screen.visibleFrame
        var snappedLeft = PetStore.shared.settings.snappedLeft

        // Extract the exact screen-space unified mascot slot bounds before snapping
        canvasView.recomputeLayout()
        let mRect = canvasView.mascotSlotRect
        var mascotLeft = curFrame.minX + mRect.minX
        var mascotRight = curFrame.minX + mRect.maxX
        var mascotBottom = curFrame.minY + mRect.minY
        let pad = SpriteCanvasView.mascotMargin
        let cornerInset = Self.defaultCornerInset

        if PetStore.shared.settings.snapToEdges {
            let snapDist: CGFloat = 48
            if abs(mascotLeft - vf.minX) < snapDist {
                snappedLeft = true
                mascotLeft = vf.minX + pad + cornerInset
                mascotRight = mascotLeft + mRect.width
            } else if abs(vf.maxX - mascotRight) < snapDist {
                snappedLeft = false
                mascotRight = vf.maxX - pad - cornerInset
                mascotLeft = mascotRight - mRect.width
            } else {
                let mascotMidX = (mascotLeft + mascotRight) * 0.5
                snappedLeft = (mascotMidX < vf.midX)
            }

            if abs(mascotBottom - vf.minY) < snapDist {
                mascotBottom = vf.minY + pad + cornerInset
            } else if abs((mascotBottom + mRect.height) - vf.maxY) < snapDist {
                mascotBottom = vf.maxY - mRect.height - pad - cornerInset
            }
        }

        // Clamp mascot strictly inside visible screen bounds so anchorX/anchorBottomY always lie inside vf
        mascotLeft = max(vf.minX + pad, min(vf.maxX - mRect.width - pad, mascotLeft))
        mascotRight = mascotLeft + mRect.width
        mascotBottom = max(vf.minY + pad, min(vf.maxY - mRect.height - pad, mascotBottom))

        let compactHeight = PetStore.shared.settings.petSize + pad * 2
        anchorX = max(vf.minX, min(vf.maxX, snappedLeft ? (mascotLeft - pad) : (mascotRight + pad)))
        anchorBottomY = max(vf.minY, min(vf.maxY - compactHeight, mascotBottom - pad))
        hasAnchor = true

        let targetSize = canvasView.requiredPanelSize()
        var finalX = snappedLeft ? anchorX : (anchorX - targetSize.width)
        finalX = max(vf.minX, min(vf.maxX - targetSize.width, finalX))
        let finalY = max(vf.minY, min(vf.maxY - targetSize.height, anchorBottomY))
        let finalFrame = NSRect(x: round(finalX), y: round(finalY), width: targetSize.width, height: targetSize.height)

        let savedAnchorX = Double(anchorX)
        let savedAnchorY = Double(anchorBottomY)
        let savedOffsetX = snappedLeft
            ? Double(max(0, anchorX - vf.minX))
            : Double(max(0, vf.maxX - anchorX))
        let savedOffsetY = Double(max(0, anchorBottomY - vf.minY))
        let savedScreenW = Double(vf.width)
        let savedScreenH = Double(vf.height)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            panel.animator().setFrame(finalFrame, display: true)
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                self?.updateMousePassthroughForCurrentCursor()
            }
        })
        canvasView.frame = NSRect(origin: .zero, size: finalFrame.size)

        PetStore.shared.updateSettings { s in
            s.anchorX = savedAnchorX
            s.anchorY = savedAnchorY
            s.windowX = Double(finalFrame.minX)
            s.windowY = Double(finalFrame.minY)
            s.edgeOffsetX = savedOffsetX
            s.edgeOffsetY = savedOffsetY
            s.anchorScreenWidth = savedScreenW
            s.anchorScreenHeight = savedScreenH
            s.snappedLeft = snappedLeft
        }
        updateMousePassthroughForCurrentCursor()
    }

    private func showContextMenu(event: NSEvent) {
        isMenuOpen = true
        panel.ignoresMouseEvents = false
        AppFocusMonitor.shared.beginMenuSession()
        let menu = buildMenu()
        menu.popUp(positioning: nil, at: canvasView.convert(event.locationInWindow, from: nil), in: canvasView)
        AppFocusMonitor.shared.endMenuSession()
        isMenuOpen = false
        updateMousePassthroughForCurrentCursor()
    }

    private func buildMenu() -> NSMenu {
        let store = PetStore.shared
        let s = store.settings
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Section 1: Live status of all 5 harnesses
        let header = NSMenuItem(title: "CuePet · 监控中的 Harness（点击切换形象）", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        for kind in HarnessKind.allCases {
            let st = store.states[kind] ?? HarnessState(harness: kind)
            let dot: String
            switch st.phase {
            case .needsInput, .needsApproval: dot = "🟠"
            case .completed: dot = "🟢"
            case .working: dot = "🔵"
            case .error: dot = "🔴"
            case .idle: dot = "⚪️"
            }
            let title = "\(dot) \(kind.displayName) · \(st.phase.badgeText)"
            let item = NSMenuItem(title: title, action: #selector(selectHarnessFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            if kind == store.activeHarness {
                item.state = .on
            }
            menu.addItem(item)
        }

        menu.addItem(.separator())

        // Focus active session (jumps straight to the exact conversation!)
        let curSt = store.currentState
        let hasRealSession = !PetStore.isVirtualSessionId(curSt.sessionId) && !curSt.title.isEmpty
        let focusTitle = hasRealSession
            ? "直达会话：\(curSt.title.truncated(22))"
            : "切回 \(curSt.hostHarness.displayName) 窗口"
        let focusItem = NSMenuItem(title: focusTitle, action: #selector(focusActiveApp), keyEquivalent: "")
        focusItem.target = self
        menu.addItem(focusItem)

        // Submenu listing all live/recent sessions across all 5 apps for 1-click direct jump
        let allLiveSessions = HarnessKind.allCases.flatMap { store.sessionsForMenu(harness: $0, limit: 4) }
        if !allLiveSessions.isEmpty {
            let sessRoot = NSMenuItem(title: "直达运行中/最近会话 (\(allLiveSessions.count))", action: nil, keyEquivalent: "")
            let sessMenu = NSMenu()
            sessMenu.autoenablesItems = false
            for s in allLiveSessions {
                let sDot: String
                switch s.phase {
                case .needsInput, .needsApproval: sDot = "🟠"
                case .completed: sDot = "🟢"
                case .working: sDot = "🔵"
                case .error: sDot = "🔴"
                case .idle: sDot = "⚪️"
                }
                let hostBadge = (s.hostHarness == s.harness)
                    ? s.harness.shortName
                    : "\(s.harness.shortName)·\(s.hostHarness.shortName)"
                let sTitle = "\(sDot) [\(hostBadge)] \(s.title.isEmpty ? s.sessionId.prefix(8).description : s.title.truncated(24)) · \(s.phase.badgeText)"
                let si = NSMenuItem(title: sTitle, action: #selector(jumpToSpecificSession(_:)), keyEquivalent: "")
                si.target = self
                si.representedObject = s
                sessMenu.addItem(si)
            }
            sessRoot.submenu = sessMenu
            menu.addItem(sessRoot)
        }

        if store.bubbleVisible {
            let dismissItem = NSMenuItem(title: "收起当前提示气泡", action: #selector(dismissCurrentBubble), keyEquivalent: "")
            dismissItem.target = self
            menu.addItem(dismissItem)
        }

        if SessionNavigator.shared.isAccessibilityGranted {
            let axOk = NSMenuItem(title: "✅ 辅助功能已授权（支持直达具体会话）", action: nil, keyEquivalent: "")
            axOk.isEnabled = false
            menu.addItem(axOk)
        } else {
            let curNeedsAx = !PetStore.isVirtualSessionId(curSt.sessionId)
                && curSt.hostHarness.requiresAXForSession(sessionId: curSt.sessionId)
            let axTitle = curNeedsAx
                ? "⚠️ 打开「辅助功能」设置（当前会话直达需授权）…"
                : "⚠️ 打开「辅助功能」设置（授权侧栏直达会话）…"
            let axGrant = NSMenuItem(title: axTitle, action: #selector(requestAccessibilityFromMenu), keyEquivalent: "")
            axGrant.target = self
            menu.addItem(axGrant)

            let relaunchItem = NSMenuItem(title: "🔄 重启 CuePet（授权后点此立即生效）", action: #selector(relaunchApp), keyEquivalent: "")
            relaunchItem.target = self
            menu.addItem(relaunchItem)
        }

        menu.addItem(.separator())

        // Test alerts submenu (preview all 5 mascots & sounds instantly!)
        let testRoot = NSMenuItem(title: "测试通知与角色切换", action: nil, keyEquivalent: "")
        let testMenu = NSMenu()
        let testCases: [(String, HarnessKind, TaskPhase)] = [
            ("Antigravity · 等待输入", .antigravity, .needsInput),
            ("Antigravity · 任务完成", .antigravity, .completed),
            ("DeepSeek · 等待授权", .dsh, .needsApproval),
            ("DeepSeek · 任务完成", .dsh, .completed),
            ("ZCode / GLM · 等待输入", .glm, .needsInput),
            ("ZCode / GLM · 任务完成", .glm, .completed),
            ("GPT / Codex · 等待输入", .gpt, .needsInput),
            ("GPT / Codex · 任务完成", .gpt, .completed),
            ("Claude · 等待授权", .claude, .needsApproval),
            ("Claude · 任务完成", .claude, .completed),
        ]
        for (label, kind, phase) in testCases {
            let ti = NSMenuItem(title: label, action: #selector(runTestAlert(_:)), keyEquivalent: "")
            ti.target = self
            ti.representedObject = "\(kind.rawValue)|\(phase.rawValue)"
            testMenu.addItem(ti)
        }
        testRoot.submenu = testMenu
        menu.addItem(testRoot)

        // Size submenu
        let sizeRoot = NSMenuItem(title: "桌宠大小", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for (label, sz) in [("超小（76px）", CGFloat(76)), ("小（92px）", CGFloat(92)), ("中（112px · 推荐）", CGFloat(112)), ("大（136px）", CGFloat(136))] {
            let si = NSMenuItem(title: label, action: #selector(setPetSize(_:)), keyEquivalent: "")
            si.target = self
            si.representedObject = sz
            si.state = abs(s.petSize - sz) < 2 ? .on : .off
            sizeMenu.addItem(si)
        }
        sizeRoot.submenu = sizeMenu
        menu.addItem(sizeRoot)

        // Toggles
        menu.addItem(toggleItem("点击/切换窗口自动切换角色", checked: s.followMouseFocus, action: #selector(toggleFollowMouseFocus)))
        menu.addItem(toggleItem("长驻后台运行中强行接管角色", checked: s.backgroundWorkingOverridesClick, action: #selector(toggleBackgroundWorkingOverride)))
        menu.addItem(toggleItem("提示音", checked: s.soundEnabled, action: #selector(toggleSound)))
        menu.addItem(buildCustomSoundMenuItem(settings: s))
        menu.addItem(buildCustomSpriteMenuItem(settings: s))
        menu.addItem(toggleItem("执行中显示紧凑进度条", checked: s.showProgressPill, action: #selector(toggleProgressPill)))
        menu.addItem(toggleItem("同时发 macOS 系统通知横幅", checked: s.systemBannerEnabled, action: #selector(toggleSystemBanner)))
        menu.addItem(toggleItem("边缘吸附与靠左翻转", checked: s.snapToEdges, action: #selector(toggleEdgeSnap)))
        let resetPosItem = NSMenuItem(title: "重置位置到右下角", action: #selector(resetPositionToBottomRight), keyEquivalent: "")
        resetPosItem.target = self
        menu.addItem(resetPosItem)
        menu.addItem(toggleItem("屏蔽子代理完成提醒", checked: s.muteSubagents, action: #selector(toggleMuteSubagents)))
        menu.addItem(toggleItem("屏蔽 Codex 定时心跳提醒", checked: s.muteCodexHeartbeats, action: #selector(toggleMuteHeartbeats)))

        menu.addItem(.separator())

        menu.addItem(toggleItem("开机自动启动", checked: isLaunchAtLoginEnabled, action: #selector(toggleLaunchAtLogin)))

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 CuePet", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    private func toggleItem(_ title: String, checked: Bool, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = checked ? .on : .off
        return item
    }

    // MARK: - Menu Actions

    @objc private func selectHarnessFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = HarnessKind(rawValue: raw) else { return }
        AppFocusMonitor.shared.cancelPending()
        PetStore.shared.selectHarnessManually(kind, showBubble: true)
    }

    @objc private func focusActiveApp() {
        openSessionFromUI(PetStore.shared.currentState, dismissCompletedBubble: true)
    }

    @objc private func jumpToSpecificSession(_ sender: NSMenuItem) {
        guard let st = sender.representedObject as? HarnessState else { return }
        openSessionFromUI(st, dismissCompletedBubble: false)
    }

    @objc private func dismissCurrentBubble() {
        PetStore.shared.dismissBubble()
    }

    @objc private func requestAccessibilityFromMenu() {
        SessionNavigator.shared.requestAccessibilityPermission(openSystemSettings: true)
    }

    @objc private func relaunchApp() {
        let bundlePath = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.35; open \"$1\"", "_", bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }

    @objc private func runTestAlert(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String else { return }
        let parts = token.split(separator: "|")
        guard parts.count == 2,
              let kind = HarnessKind(rawValue: String(parts[0])),
              let phase = TaskPhase(rawValue: String(parts[1])) else { return }
        PetStore.shared.simulateAlert(harness: kind, phase: phase)
    }

    @objc private func setPetSize(_ sender: NSMenuItem) {
        guard let sz = sender.representedObject as? CGFloat else { return }
        PetStore.shared.updateSettings { $0.petSize = sz }
    }

    @objc private func toggleFollowMouseFocus() {
        PetStore.shared.updateSettings { $0.followMouseFocus.toggle() }
    }

    @objc private func toggleBackgroundWorkingOverride() {
        PetStore.shared.updateSettings { $0.backgroundWorkingOverridesClick.toggle() }
    }

    @objc private func toggleSound() {
        let nextEnabled = !PetStore.shared.settings.soundEnabled
        PetStore.shared.updateSettings { $0.soundEnabled = nextEnabled }
        if nextEnabled {
            SoundManager.shared.preview(
                .taskDone,
                harness: PetStore.shared.activeHarness,
                volume: PetStore.shared.settings.soundVolume
            )
        }
    }

    // MARK: - Custom Sound Menu & Native Upload UI

    private func buildCustomSoundMenuItem(settings s: PetSettings) -> NSMenuItem {
        let root = NSMenuItem(title: "自定义提示音…", action: nil, keyEquivalent: "")
        let soundMenu = NSMenu()
        soundMenu.autoenablesItems = false

        // 1. Per-status global sound configuration (4 SoundCues)
        for cue in SoundCue.allCases {
            let customLabel = s.customSoundDisplayLabel(forStem: cue.stem)
            let itemTitle: String
            if let label = customLabel {
                itemTitle = "\(cue.displayName)（已自定义：\(label.truncated(24))）"
            } else {
                itemTitle = "\(cue.displayName)（默认）"
            }

            let cueRoot = NSMenuItem(title: itemTitle, action: nil, keyEquivalent: "")
            let cueMenu = NSMenu()
            cueMenu.autoenablesItems = false

            let uploadItem = NSMenuItem(title: "上传音频文件…", action: #selector(uploadGlobalCueSound(_:)), keyEquivalent: "")
            uploadItem.target = self
            uploadItem.representedObject = cue.rawValue
            cueMenu.addItem(uploadItem)

            let previewItem = NSMenuItem(title: "试听当前音效", action: #selector(previewGlobalCueSound(_:)), keyEquivalent: "")
            previewItem.target = self
            previewItem.representedObject = cue.rawValue
            cueMenu.addItem(previewItem)

            let resetItem = NSMenuItem(title: "恢复默认音效", action: #selector(resetGlobalCueSound(_:)), keyEquivalent: "")
            resetItem.target = self
            resetItem.representedObject = cue.rawValue
            resetItem.isEnabled = (customLabel != nil)
            cueMenu.addItem(resetItem)

            cueRoot.submenu = cueMenu
            soundMenu.addItem(cueRoot)
        }

        soundMenu.addItem(.separator())

        // 2. One-click universal upload across all 4 cues
        let universalItem = NSMenuItem(
            title: "一键上传通用提示音（应用到全部状态）…",
            action: #selector(uploadUniversalCustomSound),
            keyEquivalent: ""
        )
        universalItem.target = self
        soundMenu.addItem(universalItem)

        // 3. Per-role custom sounds submenu (5 HarnessKinds)
        let roleRoot = NSMenuItem(title: "按角色单独设置提示音", action: nil, keyEquivalent: "")
        let roleListMenu = NSMenu()
        roleListMenu.autoenablesItems = false

        for kind in HarnessKind.allCases {
            let roleGeneralLabel = s.customSoundDisplayLabel(forStem: kind.rawValue)
            let perCueCount = SoundCue.allCases.filter {
                SoundManager.shared.customSoundFile(forStem: $0.stem(for: kind)) != nil
            }.count

            let statusSuffix: String
            if let gen = roleGeneralLabel, perCueCount > 0 {
                statusSuffix = "（通用：\(gen.truncated(14)) + \(perCueCount)项状态）"
            } else if let gen = roleGeneralLabel {
                statusSuffix = "（已自定义：\(gen.truncated(18))）"
            } else if perCueCount > 0 {
                statusSuffix = "（已自定义 \(perCueCount) 项状态）"
            } else {
                statusSuffix = "（默认跟随全局）"
            }

            let kindRoot = NSMenuItem(
                title: "\(kind.displayName)\(statusSuffix)",
                action: nil,
                keyEquivalent: ""
            )
            let kindMenu = NSMenu()
            kindMenu.autoenablesItems = false

            let uploadRoleTitle: String
            if let gen = roleGeneralLabel {
                uploadRoleTitle = "上传角色通用提示音…（当前：\(gen.truncated(20))）"
            } else {
                uploadRoleTitle = "上传角色通用提示音…"
            }
            let uploadRoleGeneral = NSMenuItem(
                title: uploadRoleTitle,
                action: #selector(uploadRoleGeneralSound(_:)),
                keyEquivalent: ""
            )
            uploadRoleGeneral.target = self
            uploadRoleGeneral.representedObject = kind.rawValue
            kindMenu.addItem(uploadRoleGeneral)

            let previewRoleGeneral = NSMenuItem(
                title: "试听角色通用音效",
                action: #selector(previewRoleGeneralSound(_:)),
                keyEquivalent: ""
            )
            previewRoleGeneral.target = self
            previewRoleGeneral.representedObject = kind.rawValue
            kindMenu.addItem(previewRoleGeneral)

            let clearRoleGeneral = NSMenuItem(
                title: "清除角色通用提示音",
                action: #selector(resetRoleGeneralSound(_:)),
                keyEquivalent: ""
            )
            clearRoleGeneral.target = self
            clearRoleGeneral.representedObject = kind.rawValue
            clearRoleGeneral.isEnabled = (roleGeneralLabel != nil)
            kindMenu.addItem(clearRoleGeneral)

            kindMenu.addItem(.separator())

            for cue in SoundCue.allCases {
                let roleCueStem = cue.stem(for: kind)
                let roleCueLabel = s.customSoundDisplayLabel(forStem: roleCueStem)
                let rcTitle: String
                if let label = roleCueLabel {
                    rcTitle = "\(cue.displayName)（已自定义：\(label.truncated(20))）"
                } else {
                    rcTitle = "\(cue.displayName)（跟随角色/全局）"
                }

                let rcRoot = NSMenuItem(title: rcTitle, action: nil, keyEquivalent: "")
                let rcMenu = NSMenu()
                rcMenu.autoenablesItems = false
                let token = "\(kind.rawValue)|\(cue.rawValue)"

                let rcUpload = NSMenuItem(title: "上传音频文件…", action: #selector(uploadRoleCueSound(_:)), keyEquivalent: "")
                rcUpload.target = self
                rcUpload.representedObject = token
                rcMenu.addItem(rcUpload)

                let rcPreview = NSMenuItem(title: "试听当前音效", action: #selector(previewRoleCueSound(_:)), keyEquivalent: "")
                rcPreview.target = self
                rcPreview.representedObject = token
                rcMenu.addItem(rcPreview)

                let rcReset = NSMenuItem(title: "恢复默认音效", action: #selector(resetRoleCueSound(_:)), keyEquivalent: "")
                rcReset.target = self
                rcReset.representedObject = token
                rcReset.isEnabled = (roleCueLabel != nil)
                rcMenu.addItem(rcReset)

                rcRoot.submenu = rcMenu
                kindMenu.addItem(rcRoot)
            }

            kindMenu.addItem(.separator())

            let clearRoleAll = NSMenuItem(
                title: "清除该角色全部自定义音效",
                action: #selector(resetAllRoleSounds(_:)),
                keyEquivalent: ""
            )
            clearRoleAll.target = self
            clearRoleAll.representedObject = kind.rawValue
            clearRoleAll.isEnabled = SoundManager.shared.hasCustomSounds(forHarness: kind)
            kindMenu.addItem(clearRoleAll)

            kindRoot.submenu = kindMenu
            roleListMenu.addItem(kindRoot)
        }

        roleRoot.submenu = roleListMenu
        soundMenu.addItem(roleRoot)

        soundMenu.addItem(.separator())

        // 4. Sound volume submenu
        let volRoot = NSMenuItem(title: "提示音音量", action: nil, keyEquivalent: "")
        let volMenu = NSMenu()
        volMenu.autoenablesItems = false
        let volumePresets: [(String, Float)] = [
            ("30%", 0.3),
            ("60%", 0.6),
            ("80%", 0.8),
            ("100%", 1.0),
        ]
        let closestVol = volumePresets.min(by: { abs($0.1 - s.soundVolume) < abs($1.1 - s.soundVolume) })?.1 ?? 0.8
        for (label, vol) in volumePresets {
            let vi = NSMenuItem(title: label, action: #selector(setSoundVolume(_:)), keyEquivalent: "")
            vi.target = self
            vi.representedObject = NSNumber(value: vol)
            vi.state = abs(vol - closestVol) < 0.01 ? .on : .off
            volMenu.addItem(vi)
        }
        volRoot.submenu = volMenu
        soundMenu.addItem(volRoot)

        // 5. Open ~/.harness-pet/sounds/ & reset all custom sounds
        let openSoundsDir = NSMenuItem(
            title: "打开自定义提示音目录…",
            action: #selector(openCustomSoundsFolder),
            keyEquivalent: ""
        )
        openSoundsDir.target = self
        soundMenu.addItem(openSoundsDir)

        let resetAllItem = NSMenuItem(
            title: "全部恢复默认提示音",
            action: #selector(resetAllCustomSounds),
            keyEquivalent: ""
        )
        resetAllItem.target = self
        resetAllItem.isEnabled = SoundManager.shared.hasAnyCustomSounds
        soundMenu.addItem(resetAllItem)

        root.submenu = soundMenu
        return root
    }

    private func chooseAudioFileWithOpenPanel(title: String, message: String) -> URL? {
        panel.ignoresMouseEvents = true
        let openPanel = NSOpenPanel()
        openPanel.title = title
        openPanel.message = message
        openPanel.prompt = "选用此音效"
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.level = .modalPanel
        openPanel.allowedContentTypes = [.audio]

        NSApp.activate(ignoringOtherApps: true)
        let response = openPanel.runModal()
        guard response == .OK else { return nil }
        return openPanel.url
    }

    private func showSoundUploadWarning(_ error: Error) {
        panel.ignoresMouseEvents = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法导入该提示音文件"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func uploadGlobalCueSound(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let cue = SoundCue(rawValue: raw) else { return }
        let formats = SoundManager.supportedExtensions.joined(separator: " / ")
        guard let pickedURL = chooseAudioFileWithOpenPanel(
            title: "上传「\(cue.displayName)」提示音",
            message: "选择音频文件（支持 \(formats)），上传后立即生效并试听"
        ) else { return }

        do {
            let installedURL = try SoundManager.shared.installCustomSound(from: pickedURL, stem: cue.stem)
            let originalName = pickedURL.lastPathComponent
            PetStore.shared.updateSettings { s in
                s.soundEnabled = true
                s.customSoundLabels[cue.stem] = originalName
            }
            SoundManager.shared.previewFile(
                at: installedURL,
                volume: PetStore.shared.settings.soundVolume,
                fallbackSystemSound: cue.fallbackSystemSound
            )
        } catch {
            showSoundUploadWarning(error)
        }
    }

    @objc private func previewGlobalCueSound(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let cue = SoundCue(rawValue: raw) else { return }
        SoundManager.shared.preview(cue, volume: PetStore.shared.settings.soundVolume)
    }

    @objc private func resetGlobalCueSound(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let cue = SoundCue(rawValue: raw) else { return }
        SoundManager.shared.removeCustomSound(stem: cue.stem)
        PetStore.shared.updateSettings { s in
            s.customSoundLabels.removeValue(forKey: cue.stem)
        }
    }

    @objc private func uploadUniversalCustomSound() {
        let formats = SoundManager.supportedExtensions.joined(separator: " / ")
        guard let pickedURL = chooseAudioFileWithOpenPanel(
            title: "一键上传通用提示音（全部状态）",
            message: "选择音频文件（支持 \(formats)），将同时应用到任务完成、等待输入、等待授权和任务出错"
        ) else { return }

        do {
            var firstInstalled: URL?
            for cue in SoundCue.allCases {
                let url = try SoundManager.shared.installCustomSound(from: pickedURL, stem: cue.stem)
                if firstInstalled == nil {
                    firstInstalled = url
                }
            }
            let originalName = pickedURL.lastPathComponent
            PetStore.shared.updateSettings { s in
                s.soundEnabled = true
                for cue in SoundCue.allCases {
                    s.customSoundLabels[cue.stem] = originalName
                }
            }
            if let url = firstInstalled {
                SoundManager.shared.previewFile(at: url, volume: PetStore.shared.settings.soundVolume)
            } else {
                SoundManager.shared.preview(.taskDone, volume: PetStore.shared.settings.soundVolume)
            }
        } catch {
            showSoundUploadWarning(error)
        }
    }

    @objc private func uploadRoleGeneralSound(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = HarnessKind(rawValue: raw) else { return }
        let formats = SoundManager.supportedExtensions.joined(separator: " / ")
        guard let pickedURL = chooseAudioFileWithOpenPanel(
            title: "上传 \(kind.displayName) 通用提示音",
            message: "选择音频文件（支持 \(formats)），将作为 \(kind.displayName) 的专属默认提示音"
        ) else { return }

        do {
            let installedURL = try SoundManager.shared.installCustomSound(from: pickedURL, stem: kind.rawValue)
            let originalName = pickedURL.lastPathComponent
            PetStore.shared.updateSettings { s in
                s.soundEnabled = true
                s.customSoundLabels[kind.rawValue] = originalName
            }
            SoundManager.shared.previewFile(at: installedURL, volume: PetStore.shared.settings.soundVolume)
        } catch {
            showSoundUploadWarning(error)
        }
    }

    @objc private func previewRoleGeneralSound(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = HarnessKind(rawValue: raw) else { return }
        if let roleURL = SoundManager.shared.customSoundFile(forStem: kind.rawValue) {
            SoundManager.shared.previewFile(at: roleURL, volume: PetStore.shared.settings.soundVolume)
        } else {
            SoundManager.shared.preview(.taskDone, harness: kind, volume: PetStore.shared.settings.soundVolume)
        }
    }

    @objc private func resetRoleGeneralSound(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = HarnessKind(rawValue: raw) else { return }
        SoundManager.shared.removeCustomSound(stem: kind.rawValue)
        PetStore.shared.updateSettings { s in
            s.customSoundLabels.removeValue(forKey: kind.rawValue)
        }
    }

    @objc private func uploadRoleCueSound(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String else { return }
        let parts = token.split(separator: "|")
        guard parts.count == 2,
              let kind = HarnessKind(rawValue: String(parts[0])),
              let cue = SoundCue(rawValue: String(parts[1])) else { return }

        let formats = SoundManager.supportedExtensions.joined(separator: " / ")
        let stem = cue.stem(for: kind)
        guard let pickedURL = chooseAudioFileWithOpenPanel(
            title: "上传 \(kind.displayName) · \(cue.displayName) 提示音",
            message: "选择音频文件（支持 \(formats)），仅在 \(kind.displayName) 触发「\(cue.displayName)」时播放"
        ) else { return }

        do {
            let installedURL = try SoundManager.shared.installCustomSound(from: pickedURL, stem: stem)
            let originalName = pickedURL.lastPathComponent
            PetStore.shared.updateSettings { s in
                s.soundEnabled = true
                s.customSoundLabels[stem] = originalName
            }
            SoundManager.shared.previewFile(
                at: installedURL,
                volume: PetStore.shared.settings.soundVolume,
                fallbackSystemSound: cue.fallbackSystemSound
            )
        } catch {
            showSoundUploadWarning(error)
        }
    }

    @objc private func previewRoleCueSound(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String else { return }
        let parts = token.split(separator: "|")
        guard parts.count == 2,
              let kind = HarnessKind(rawValue: String(parts[0])),
              let cue = SoundCue(rawValue: String(parts[1])) else { return }
        SoundManager.shared.preview(cue, harness: kind, volume: PetStore.shared.settings.soundVolume)
    }

    @objc private func resetRoleCueSound(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String else { return }
        let parts = token.split(separator: "|")
        guard parts.count == 2,
              let kind = HarnessKind(rawValue: String(parts[0])),
              let cue = SoundCue(rawValue: String(parts[1])) else { return }
        let stem = cue.stem(for: kind)
        SoundManager.shared.removeCustomSound(stem: stem)
        PetStore.shared.updateSettings { s in
            s.customSoundLabels.removeValue(forKey: stem)
        }
    }

    @objc private func resetAllRoleSounds(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = HarnessKind(rawValue: raw) else { return }
        SoundManager.shared.removeCustomSounds(forHarness: kind)
        PetStore.shared.updateSettings { s in
            s.customSoundLabels.removeValue(forKey: kind.rawValue)
            for cue in SoundCue.allCases {
                s.customSoundLabels.removeValue(forKey: cue.stem(for: kind))
            }
        }
    }

    @objc private func setSoundVolume(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        let vol = max(0, min(1, num.floatValue))
        PetStore.shared.updateSettings { $0.soundVolume = vol }
        SoundManager.shared.preview(.taskDone, harness: PetStore.shared.activeHarness, volume: vol)
    }

    @objc private func openCustomSoundsFolder() {
        let dir = SoundManager.shared.ensureCustomSoundsFolder()
        NSWorkspace.shared.open(dir)
    }

    @objc private func resetAllCustomSounds() {
        SoundManager.shared.removeAllCustomSounds()
        PetStore.shared.updateSettings { $0.customSoundLabels.removeAll() }
    }

    @objc private func toggleProgressPill() {
        PetStore.shared.updateSettings { $0.showProgressPill.toggle() }
    }

    @objc private func toggleSystemBanner() {
        PetStore.shared.updateSettings { $0.systemBannerEnabled.toggle() }
    }

    @objc private func toggleEdgeSnap() {
        PetStore.shared.updateSettings { $0.snapToEdges.toggle() }
    }

    @objc private func resetPositionToBottomRight() {
        guard let screen = Self.activeTargetScreen(fallbackPanelScreen: panel.screen) else { return }
        applyDefaultBottomRightPosition(on: screen, persistSettings: true)
    }

    @objc private func toggleMuteSubagents() {
        PetStore.shared.updateSettings { $0.muteSubagents.toggle() }
    }

    @objc private func toggleMuteHeartbeats() {
        PetStore.shared.updateSettings { $0.muteCodexHeartbeats.toggle() }
    }

    // MARK: - Custom Character Skin Menu & Zero-CLI AI Cutout Upload UI

    private func buildCustomSpriteMenuItem(settings s: PetSettings) -> NSMenuItem {
        let root = NSMenuItem(title: "自定义角色皮肤…", action: nil, keyEquivalent: "")
        let skinMenu = NSMenu()
        skinMenu.autoenablesItems = false

        for kind in HarnessKind.allCases {
            let customLabel = s.customSpriteDisplayLabel(for: kind)
            let roleTitle: String
            if let label = customLabel {
                roleTitle = "\(kind.displayName)（已自定义：\(label.truncated(22))）"
            } else {
                roleTitle = "\(kind.displayName)（默认）"
            }

            let kindRoot = NSMenuItem(title: roleTitle, action: nil, keyEquivalent: "")
            let kindMenu = NSMenu()
            kindMenu.autoenablesItems = false

            let smartUpload = NSMenuItem(
                title: "上传图片（智能抠图 · 推荐）…",
                action: #selector(uploadCustomSprite(_:)),
                keyEquivalent: ""
            )
            smartUpload.target = self
            smartUpload.representedObject = "\(kind.rawValue)|\(SpriteImportMode.smartAuto.rawValue)"
            kindMenu.addItem(smartUpload)

            let forceVisionUpload = NSMenuItem(
                title: "上传图片（强制 AI 主体抠图）…",
                action: #selector(uploadCustomSprite(_:)),
                keyEquivalent: ""
            )
            forceVisionUpload.target = self
            forceVisionUpload.representedObject = "\(kind.rawValue)|\(SpriteImportMode.forceVision.rawValue)"
            kindMenu.addItem(forceVisionUpload)

            let chromaUpload = NSMenuItem(
                title: "上传绿幕图（#00FF00 去溢色精抠）…",
                action: #selector(uploadCustomSprite(_:)),
                keyEquivalent: ""
            )
            chromaUpload.target = self
            chromaUpload.representedObject = "\(kind.rawValue)|\(SpriteImportMode.chromaGreen.rawValue)"
            kindMenu.addItem(chromaUpload)

            let rawUpload = NSMenuItem(
                title: "原样导入（不抠图，适合已透明 PNG/WebP）…",
                action: #selector(uploadCustomSprite(_:)),
                keyEquivalent: ""
            )
            rawUpload.target = self
            rawUpload.representedObject = "\(kind.rawValue)|\(SpriteImportMode.keepOriginalAlpha.rawValue)"
            kindMenu.addItem(rawUpload)

            kindMenu.addItem(.separator())

            let previewRole = NSMenuItem(
                title: "立即预览该角色",
                action: #selector(previewCharacterSkin(_:)),
                keyEquivalent: ""
            )
            previewRole.target = self
            previewRole.representedObject = kind.rawValue
            kindMenu.addItem(previewRole)

            let resetRole = NSMenuItem(
                title: "恢复默认立绘",
                action: #selector(resetRoleSprite(_:)),
                keyEquivalent: ""
            )
            resetRole.target = self
            resetRole.representedObject = kind.rawValue
            resetRole.isEnabled = (customLabel != nil)
            kindMenu.addItem(resetRole)

            kindRoot.submenu = kindMenu
            skinMenu.addItem(kindRoot)
        }

        skinMenu.addItem(.separator())

        let openDirItem = NSMenuItem(
            title: "打开自定义皮肤目录…",
            action: #selector(openCustomSkinsFolder),
            keyEquivalent: ""
        )
        openDirItem.target = self
        skinMenu.addItem(openDirItem)

        let resetAllItem = NSMenuItem(
            title: "全部恢复默认皮肤",
            action: #selector(resetAllCustomSprites),
            keyEquivalent: ""
        )
        resetAllItem.target = self
        resetAllItem.isEnabled = SpriteManager.shared.hasAnyCustomSprites
        skinMenu.addItem(resetAllItem)

        root.submenu = skinMenu
        return root
    }

    private func chooseImageFileWithOpenPanel(title: String, message: String) -> URL? {
        panel.ignoresMouseEvents = true
        AppFocusMonitor.shared.beginMenuSession()
        defer { AppFocusMonitor.shared.endMenuSession() }

        let openPanel = NSOpenPanel()
        openPanel.title = title
        openPanel.message = message
        openPanel.prompt = "选用此立绘"
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.level = .modalPanel
        openPanel.allowedContentTypes = [.image]

        NSApp.activate(ignoringOtherApps: true)
        let response = openPanel.runModal()
        guard response == .OK else { return nil }
        return openPanel.url
    }

    private func showSpriteUploadWarning(_ error: Error) {
        panel.ignoresMouseEvents = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法导入该角色立绘"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func uploadCustomSprite(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String else { return }
        let parts = token.split(separator: "|")
        guard parts.count == 2,
              let kind = HarnessKind(rawValue: String(parts[0])),
              let mode = SpriteImportMode(rawValue: String(parts[1])) else { return }

        let formats = SpriteManager.supportedExtensions.prefix(7).joined(separator: " / ").uppercased()
        let modeHint: String
        switch mode {
        case .smartAuto:
            modeHint = "自动识别透明图、白底/彩底插画（Apple Vision AI 主体抠图去白边）或 #00FF00 绿幕图"
        case .forceVision:
            modeHint = "强制使用 Apple Vision 神经网络提取角色主体并去除边缘背景光晕"
        case .chromaGreen:
            modeHint = "自动去除 #00FF00 绿幕背景及发丝/衣角绿色溢色"
        case .keepOriginalAlpha:
            modeHint = "保留原图透明度与背景不抠图，仅紧致裁剪边缘透明留白"
        }

        guard let pickedURL = chooseImageFileWithOpenPanel(
            title: "上传 \(kind.displayName) 角色立绘",
            message: "支持 \(formats) 等常见图片，无需改名（\(modeHint)），导入后立即生效"
        ) else { return }

        let originalName = pickedURL.lastPathComponent
        SpriteManager.shared.installCustomSpriteAsync(from: pickedURL, for: kind, mode: mode) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                AppFocusMonitor.shared.cancelPending()
                PetStore.shared.updateSettings { s in
                    s.customSpriteLabels[kind.rawValue] = originalName
                }
                self.canvasView.reloadSprites()
                PetStore.shared.selectHarnessManually(kind, showBubble: false)
                self.syncUI()
                self.resizePanelTightToContent(allowShrink: true)
            case .failure(let error):
                self.showSpriteUploadWarning(error)
            }
        }
    }

    @objc private func previewCharacterSkin(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = HarnessKind(rawValue: raw) else { return }
        AppFocusMonitor.shared.cancelPending()
        canvasView.reloadSprites()
        PetStore.shared.selectHarnessManually(kind, showBubble: false)
    }

    @objc private func resetRoleSprite(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = HarnessKind(rawValue: raw) else { return }
        SpriteManager.shared.removeCustomSprite(for: kind)
        PetStore.shared.updateSettings { s in
            s.customSpriteLabels.removeValue(forKey: kind.rawValue)
        }
        canvasView.reloadSprites()
        syncUI()
        resizePanelTightToContent(allowShrink: true)
    }

    @objc private func resetAllCustomSprites() {
        SpriteManager.shared.removeAllCustomSprites()
        PetStore.shared.updateSettings { s in
            s.customSpriteLabels.removeAll()
        }
        canvasView.reloadSprites()
        syncUI()
        resizePanelTightToContent(allowShrink: true)
    }

    @objc private func openCustomSkinsFolder() {
        let dir = SpriteManager.shared.ensureCustomSpritesFolder()
        NSWorkspace.shared.open(dir)
        canvasView.reloadSprites()
    }

    private var isLaunchAtLoginEnabled: Bool {
        LaunchAgentHelper.isEnabled()
    }

    @objc private func toggleLaunchAtLogin() {
        LaunchAgentHelper.setEnabled(!isLaunchAtLoginEnabled)
        updateStatusBarTitle()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

enum LaunchAgentHelper {
    private static let label = "com.agy.harnesspet"
    private static var legacyPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func migrateLegacyPlistIfNeeded() {
        guard FileManager.default.fileExists(atPath: legacyPlistURL.path),
              let execPath = Bundle.main.executablePath,
              execPath.hasPrefix("/Applications/CuePet.app/"),
              let text = try? String(contentsOf: legacyPlistURL, encoding: .utf8),
              text.contains("HarnessPet.app") else {
            return
        }
        enableLegacyPlistFallback()
    }

    static func removeStalePlist() {
        if FileManager.default.fileExists(atPath: legacyPlistURL.path) {
            try? FileManager.default.removeItem(at: legacyPlistURL)
        }
    }

    static func isEnabled() -> Bool {
        if SMAppService.mainApp.status == .enabled {
            return true
        }
        return FileManager.default.fileExists(atPath: legacyPlistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        // Always clean up stale LaunchAgents plist when toggled
        removeStalePlist()
        if enabled {
            do {
                try SMAppService.mainApp.register()
            } catch {
                // Graceful fallback when running unsigned or outside /Applications in dev builds
                enableLegacyPlistFallback()
            }
        } else {
            if SMAppService.mainApp.status == .enabled {
                try? SMAppService.mainApp.unregister()
            }
        }
    }

    private static func enableLegacyPlistFallback() {
        let execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": false,
        ]
        try? FileManager.default.createDirectory(at: legacyPlistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) {
            try? data.write(to: legacyPlistURL, options: .atomic)
        }
    }
}
