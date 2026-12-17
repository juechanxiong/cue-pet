import AppKit
import CoreGraphics
import Foundation
import QuartzCore

struct SpriteAsset {
    let image: NSImage
    /// Tight non-transparent pixel rect in image pixel coordinates (origin top-left for CGImage cropping)
    let tightCropRect: CGRect
    /// Aspect ratio = tightWidth / tightHeight
    let aspectRatio: CGFloat
    /// Normalized horizontal visual center of mass within `tightCropRect` (gently clamped around 0.5)
    /// so characters with asymmetric tails/ears/props align head-to-head during cross-dissolves!
    let visualCenterX: CGFloat
    /// Downsampled alpha mask (maskW x maskH, row-major top-to-bottom) over tightCropRect for O(1) pixel hit-testing
    let maskWidth: Int
    let maskHeight: Int
    let alphaMask: [UInt8]
    /// Cropped tight NSImage ready for crisp drawing with zero transparent side margins
    let tightImage: NSImage

    func isOpaque(atNormalizedX nx: CGFloat, normalizedYFromTop ny: CGFloat) -> Bool {
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1, maskWidth > 0, maskHeight > 0 else { return false }
        let px = min(maskWidth - 1, max(0, Int(nx * CGFloat(maskWidth))))
        let py = min(maskHeight - 1, max(0, Int(ny * CGFloat(maskHeight))))
        return alphaMask[py * maskWidth + px] > 28
    }

    static func build(from url: URL) -> SpriteAsset? {
        guard let img = NSImage(contentsOf: url),
              let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let w = cg.width
        let h = cg.height
        guard w > 0, h > 0 else { return nil }

        // Read RGBA pixels to compute exact tight non-transparent bounding box & visual horizontal centroid
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var minX = w, minY = h, maxX = 0, maxY = 0
        var weightedSumX: Double = 0
        var totalWeight: Double = 0
        for y in 0..<h {
            let rowOff = y * w * 4
            // Weight upper 70% (head & torso) slightly higher than side tails so faces align dead-center
            let headBias: Double = (Double(y) < Double(h) * 0.70) ? 1.35 : 0.85
            for x in 0..<w {
                let a = buf[rowOff + x * 4 + 3]
                if a > 20 {
                    if x < minX { minX = x }
                    if y < minY { minY = y }
                    if x > maxX { maxX = x }
                    if y > maxY { maxY = y }
                    let wgt = Double(a) * headBias
                    weightedSumX += Double(x) * wgt
                    totalWeight += wgt
                }
            }
        }
        guard maxX > minX, maxY > minY else { return nil }

        let padPx = 1
        let rx = max(0, minX - padPx)
        let ry = max(0, minY - padPx)
        let rw = min(w - rx, (maxX - minX + 1) + padPx * 2)
        let rh = min(h - ry, (maxY - minY + 1) + padPx * 2)
        let cropRect = CGRect(x: rx, y: ry, width: rw, height: rh)

        guard let croppedCG = cg.cropping(to: cropRect) else { return nil }
        let tightImg = NSImage(cgImage: croppedCG, size: NSSize(width: rw, height: rh))

        let rawCentroid: CGFloat
        if totalWeight > 0 {
            rawCentroid = CGFloat((weightedSumX / totalWeight - Double(rx)) / Double(max(1, rw)))
        } else {
            rawCentroid = 0.5
        }
        let clampedCentroid = max(0.45, min(0.55, rawCentroid))

        // Build compact 96px-tall alpha mask over the tight crop for instant pixel-accurate hitTest
        let maskH = min(96, rh)
        let maskW = max(1, Int(round(CGFloat(maskH) * CGFloat(rw) / CGFloat(rh))))
        var maskRGBA = [UInt8](repeating: 0, count: maskW * maskH * 4)
        if let mCtx = CGContext(
            data: &maskRGBA,
            width: maskW,
            height: maskH,
            bitsPerComponent: 8,
            bytesPerRow: maskW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            mCtx.interpolationQuality = .medium
            mCtx.draw(croppedCG, in: CGRect(x: 0, y: 0, width: maskW, height: maskH))
        }
        var alphaMask = [UInt8](repeating: 0, count: maskW * maskH)
        for i in 0..<(maskW * maskH) {
            alphaMask[i] = maskRGBA[i * 4 + 3]
        }

        let ratio = max(0.45, min(1.35, CGFloat(rw) / CGFloat(rh)))
        return SpriteAsset(
            image: img,
            tightCropRect: cropRect,
            aspectRatio: ratio,
            visualCenterX: clampedCentroid,
            maskWidth: maskW,
            maskHeight: maskH,
            alphaMask: alphaMask,
            tightImage: tightImg
        )
    }
}

final class SpriteCanvasView: NSView {
    private enum AccessoryVisual {
        case none
        case pill(HarnessState)
        case bubble(HarnessState)

        var isNone: Bool {
            if case .none = self { return true }
            return false
        }

        var kindTag: Int {
            switch self {
            case .none: return 0
            case .pill: return 1
            case .bubble: return 2
            }
        }
    }

    var onRequestContextMenu: ((NSEvent) -> Void)?
    var onDragFinished: (() -> Void)?
    var onBubbleClicked: (() -> Void)?
    var onDismissClicked: (() -> Void)?
    var onCycleUrgentClicked: (() -> Void)?
    var onMascotClicked: (() -> Void)?
    var onTransitionSettled: (() -> Void)?
    var onSpritesReloaded: (() -> Void)?

    private var spriteCache: [String: SpriteAsset] = [:]
    private var spriteMtimes: [String: Date] = [:]
    private var spritePaths: [String: String] = [:]

    // 120Hz seamless multi-sprite optical morph state (interruptible mid-flight with zero jump!)
    private var targetHarness: HarnessKind?
    private var startWeights: [HarnessKind: CGFloat] = [:]
    private var currentWeights: [HarnessKind: CGFloat] = [:]

    // Smooth accessory (speech bubble / progress pill) fade-in & fade-out state
    private var activeAccessory: AccessoryVisual = .none
    private var outgoingAccessory: AccessoryVisual = .none
    private var accessoryStartAlpha: CGFloat = 1.0
    private var accessoryTargetAlpha: CGFloat = 1.0
    private var accessoryCurrentAlpha: CGFloat = 1.0
    private var outgoingAccessoryStartAlpha: CGFloat = 0.0
    private var outgoingAccessoryCurrentAlpha: CGFloat = 0.0

    private var transitionStartedAt: CFTimeInterval = 0
    private let transitionDuration: CFTimeInterval = 0.045
    private var transitionTimer: Timer?

    private var pulsePhase: CGFloat = 0
    private var pulseTimer: Timer?
    private var skinWatchTimer: Timer?

    // Drag tracking
    private var dragStartScreenPoint: NSPoint = .zero
    private var dragStartWindowOrigin: NSPoint = .zero
    private(set) var isDraggingMascot = false
    private var didDragMove = false
    private(set) var hoverClose = false
    private(set) var hoverBubble = false

    /// Constant perimeter around the unified mascot slot so toggling urgent pulse glow NEVER shifts the mascot!
    /// (All transparent margin pixels remain 100% click-through via `isPointOnMascotPixels`.)
    static let mascotMargin: CGFloat = 8
    static let edgePad: CGFloat = 4
    static let bubbleWidth: CGFloat = 282
    static let bubbleHeight: CGFloat = 112
    static let bubbleGap: CGFloat = 14
    static let pillWidth: CGFloat = 224
    static let pillHeight: CGFloat = 26
    static let pillGap: CGFloat = 6

    /// Unified screen-locked slot shared identically by all 5 mascots
    private(set) var mascotSlotRect: NSRect = .zero
    /// Exact tight rect of the currently active mascot inside `mascotSlotRect` (for pixel-accurate hit-testing)
    private(set) var mascotRect: NSRect = .zero
    private var statusDotRect: NSRect = .zero
    private var bubbleRect: NSRect = .zero
    private var closeBtnRect: NSRect = .zero
    private var urgentSwitchRect: NSRect = .zero
    private var progressPillRect: NSRect = .zero

    var isAnimatingTransition: Bool {
        transitionTimer != nil
    }

    override var isFlipped: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        reloadSprites()
        startPulseTimerIfNeeded()
        let watch = Timer(timeInterval: 10.0, repeats: true) { [weak self] _ in
            self?.reloadSprites()
        }
        RunLoop.main.add(watch, forMode: .common)
        skinWatchTimer = watch
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        transitionTimer?.invalidate()
        pulseTimer?.invalidate()
        skinWatchTimer?.invalidate()
    }

    /// Unified slot width across all 5 loaded mascots so idle switches require ZERO window resizes!
    func unifiedSlotWidth(forPetHeight petH: CGFloat) -> CGFloat {
        let maxRatio = max(0.74, spriteCache.values.map(\.aspectRatio).max() ?? 0.79)
        return ceil(petH * maxRatio)
    }

    /// Computes the exact window size required for the current target state (invariant across all 5 idle mascots!).
    func requiredPanelSize() -> NSSize {
        let store = PetStore.shared
        let st = store.currentState
        let petH = store.settings.petSize
        let slotW = unifiedSlotWidth(forPetHeight: petH)
        let pad = Self.mascotMargin
        let baseW = slotW + pad * 2
        let baseH = petH + pad * 2

        if store.bubbleVisible {
            let w = max(baseW, Self.bubbleWidth + Self.edgePad * 2)
            let h = pad + petH + Self.bubbleGap + Self.bubbleHeight + Self.edgePad + 6
            return NSSize(width: ceil(w), height: ceil(h))
        } else if st.phase == .working && store.settings.showProgressPill {
            let w = max(baseW, Self.pillWidth + Self.edgePad * 2)
            let h = pad + petH + Self.pillGap + Self.pillHeight + Self.edgePad + 4
            return NSSize(width: ceil(w), height: ceil(h))
        } else {
            return NSSize(width: ceil(baseW), height: ceil(baseH))
        }
    }

    /// Updates hover visual state from a screen-space cursor location (used by PetWindowController mouse monitor).
    func updateHover(atViewPoint p: NSPoint?) {
        recomputeLayout()
        let newClose: Bool
        let newBubble: Bool
        if let p = p, !bubbleRect.isEmpty {
            newClose = !closeBtnRect.isEmpty && closeBtnRect.contains(p)
            newBubble = bubbleRect.contains(p) && !newClose
        } else {
            newClose = false
            newBubble = false
        }
        if newClose != hoverClose || newBubble != hoverBubble {
            hoverClose = newClose
            hoverBubble = newBubble
            needsDisplay = true
        }
    }

    /// Returns true ONLY when the view-space point lands on a visible interactive region:
    /// speech bubble, progress pill, live status dot, or an opaque pixel of the mascot cutout!
    func isInteractiveAt(viewPoint point: NSPoint) -> Bool {
        recomputeLayout()
        if !bubbleRect.isEmpty && bubbleRect.contains(point) { return true }
        if !progressPillRect.isEmpty && progressPillRect.contains(point) { return true }
        if !statusDotRect.isEmpty && statusDotRect.contains(point) { return true }
        return isPointOnMascotPixels(point)
    }

    func reloadSprites() {
        let fm = FileManager.default
        let customDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".harness-pet/sprites", isDirectory: true)
        var didChange = false
        for kind in HarnessKind.allCases {
            let fileName = kind.spriteFileName
            let cacheKey = kind.rawValue
            let candidates: [URL] = [
                customDir.appendingPathComponent(fileName),
                Bundle.main.resourceURL?.appendingPathComponent("sprites/\(fileName)"),
                URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("assets/sprites/\(fileName)"),
            ].compactMap { $0 }

            if let url = candidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                let mtime = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
                if spriteCache[cacheKey] == nil || spriteMtimes[cacheKey] != mtime || spritePaths[cacheKey] != url.path {
                    if let asset = SpriteAsset.build(from: url) {
                        spriteCache[cacheKey] = asset
                        spriteMtimes[cacheKey] = mtime
                        spritePaths[cacheKey] = url.path
                        didChange = true
                    }
                }
            }
        }
        if didChange {
            needsDisplay = true
            onSpritesReloaded?()
        }
    }

    /// Prepares smooth 120Hz in-canvas mascot & accessory transitions BEFORE PetWindowController resizes the panel.
    func prepareTransitionForCurrentState() {
        let store = PetStore.shared
        let st = store.currentState
        let nextHarness = st.harness

        let nextAccessory: AccessoryVisual
        if store.bubbleVisible {
            nextAccessory = .bubble(st)
        } else if st.phase == .working && store.settings.showProgressPill {
            nextAccessory = .pill(st)
        } else {
            nextAccessory = .none
        }

        // First render initialization: snap directly with no animation
        guard let prevTarget = targetHarness else {
            targetHarness = nextHarness
            currentWeights = [nextHarness: 1.0]
            startWeights = currentWeights
            activeAccessory = nextAccessory
            outgoingAccessory = .none
            accessoryCurrentAlpha = nextAccessory.isNone ? 0.0 : 1.0
            accessoryTargetAlpha = accessoryCurrentAlpha
            outgoingAccessoryCurrentAlpha = 0.0
            recomputeLayout()
            startPulseTimerIfNeeded()
            needsDisplay = true
            return
        }

        let mascotChanged = (prevTarget != nextHarness)
        let prevAccTag = activeAccessory.kindTag
        let nextAccTag = nextAccessory.kindTag
        let accessoryKindChanged = (prevAccTag != nextAccTag)

        // Always keep live text/details up to date if the same accessory type stays visible
        if !accessoryKindChanged {
            activeAccessory = nextAccessory
        }

        if mascotChanged || accessoryKindChanged {
            // Normalize current in-flight weights so mid-transition interruptions never jump
            var snapshot = currentWeights.filter { $0.value > 0.002 }
            if snapshot.isEmpty {
                snapshot = [prevTarget: 1.0]
            }
            let sum = snapshot.values.reduce(0, +)
            if sum > 0 {
                for k in snapshot.keys { snapshot[k]! /= sum }
            }
            startWeights = snapshot
            targetHarness = nextHarness

            if accessoryKindChanged {
                if !activeAccessory.isNone && accessoryCurrentAlpha > 0.02 {
                    outgoingAccessory = activeAccessory
                    outgoingAccessoryStartAlpha = accessoryCurrentAlpha
                    outgoingAccessoryCurrentAlpha = accessoryCurrentAlpha
                } else if outgoingAccessoryCurrentAlpha <= 0.02 {
                    outgoingAccessory = .none
                    outgoingAccessoryStartAlpha = 0.0
                    outgoingAccessoryCurrentAlpha = 0.0
                } else {
                    outgoingAccessoryStartAlpha = outgoingAccessoryCurrentAlpha
                }

                activeAccessory = nextAccessory
                if nextAccessory.isNone {
                    accessoryStartAlpha = 0.0
                    accessoryCurrentAlpha = 0.0
                    accessoryTargetAlpha = 0.0
                } else {
                    // Smooth fade-in when switching from none (or from pill -> bubble)
                    let startA: CGFloat = (prevAccTag == 0) ? 0.0 : 0.35
                    accessoryStartAlpha = startA
                    accessoryCurrentAlpha = startA
                    accessoryTargetAlpha = 1.0
                }
            } else {
                // Mascot changed while keeping same accessory type (or both none)
                accessoryStartAlpha = accessoryCurrentAlpha
                accessoryTargetAlpha = nextAccessory.isNone ? 0.0 : 1.0
                outgoingAccessoryStartAlpha = outgoingAccessoryCurrentAlpha
            }

            transitionStartedAt = CACurrentMediaTime()
            startTransitionTimerIfNeeded()
        }

        recomputeLayout()
        startPulseTimerIfNeeded()
        needsDisplay = true
    }

    private func startTransitionTimerIfNeeded() {
        guard transitionTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            self?.stepTransition()
        }
        RunLoop.main.add(t, forMode: .common)
        transitionTimer = t
    }

    private func stepTransition() {
        guard let target = targetHarness else {
            finishTransition()
            return
        }
        let elapsed = CACurrentMediaTime() - transitionStartedAt
        let rawT = min(1.0, max(0.0, elapsed / transitionDuration))
        // Snappy cubic ease-out: responds on the very first frame and settles smoothly with zero lag
        let inv = 1.0 - rawT
        let s = CGFloat(1.0 - inv * inv * inv)

        var nextWeights: [HarnessKind: CGFloat] = [:]
        for (k, w0) in startWeights where k != target {
            let w = w0 * (1.0 - s)
            if w > 0.002 {
                nextWeights[k] = w
            }
        }
        let targetStart = startWeights[target] ?? 0.0
        nextWeights[target] = targetStart + (1.0 - targetStart) * s
        currentWeights = nextWeights

        accessoryCurrentAlpha = accessoryStartAlpha + (accessoryTargetAlpha - accessoryStartAlpha) * s
        outgoingAccessoryCurrentAlpha = outgoingAccessoryStartAlpha * (1.0 - s)

        if rawT >= 1.0 {
            finishTransition()
        } else {
            needsDisplay = true
        }
    }

    private func finishTransition() {
        transitionTimer?.invalidate()
        transitionTimer = nil
        if let target = targetHarness {
            currentWeights = [target: 1.0]
            startWeights = currentWeights
        }
        accessoryCurrentAlpha = accessoryTargetAlpha
        outgoingAccessory = .none
        outgoingAccessoryCurrentAlpha = 0.0
        outgoingAccessoryStartAlpha = 0.0
        needsDisplay = true
        onTransitionSettled?()
    }

    private func startPulseTimerIfNeeded() {
        let st = PetStore.shared.currentState
        let needsPulse = st.phase.isUrgentAttention
        if needsPulse && pulseTimer == nil {
            let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.pulsePhase += 0.15
                if self.pulsePhase > .pi * 2 { self.pulsePhase -= .pi * 2 }
                self.needsDisplay = true
            }
            RunLoop.main.add(t, forMode: .common)
            pulseTimer = t
        } else if !needsPulse, let t = pulseTimer {
            t.invalidate()
            pulseTimer = nil
            pulsePhase = 0
        }
    }

    private func mascotDrawRect(for kind: HarnessKind, in slot: NSRect, snappedLeft: Bool) -> NSRect {
        let asset = spriteCache[kind.rawValue]
        let ratio = asset?.aspectRatio ?? 0.74
        let w = min(slot.width, ceil(slot.height * ratio))
        let rawCentroid = asset?.visualCenterX ?? 0.5
        let effectiveCentroid = snappedLeft ? (1.0 - rawCentroid) : rawCentroid
        let rawX = slot.midX - w * effectiveCentroid
        let clampedX = max(slot.minX, min(slot.maxX - w, rawX))
        let alignedX = round(clampedX * 2.0) * 0.5
        return NSRect(x: alignedX, y: slot.minY, width: w, height: slot.height)
    }

    private func computeBubbleFrame() -> NSRect {
        let snappedLeft = PetStore.shared.settings.snappedLeft
        let bw: CGFloat = min(Self.bubbleWidth, max(120, bounds.width - Self.edgePad * 2))
        let bh: CGFloat = Self.bubbleHeight
        let bx: CGFloat = snappedLeft ? Self.edgePad : max(Self.edgePad, bounds.width - bw - Self.edgePad)
        let by: CGFloat = mascotSlotRect.maxY + Self.bubbleGap
        return NSRect(x: bx, y: by, width: bw, height: bh)
    }

    private func computePillFrame() -> NSRect {
        let snappedLeft = PetStore.shared.settings.snappedLeft
        let pw: CGFloat = min(Self.pillWidth, max(100, bounds.width - Self.edgePad * 2))
        let ph: CGFloat = Self.pillHeight
        let px: CGFloat = snappedLeft ? Self.edgePad : max(Self.edgePad, bounds.width - pw - Self.edgePad)
        let py: CGFloat = mascotSlotRect.maxY + Self.pillGap
        return NSRect(x: px, y: py, width: pw, height: ph)
    }

    func recomputeLayout() {
        let store = PetStore.shared
        let st = store.currentState
        let petH = store.settings.petSize
        let slotW = unifiedSlotWidth(forPetHeight: petH)
        let snappedLeft = store.settings.snappedLeft
        let pad = Self.mascotMargin

        let slotX: CGFloat = snappedLeft ? pad : max(pad, bounds.width - slotW - pad)
        let slotY: CGFloat = pad
        mascotSlotRect = NSRect(x: slotX, y: slotY, width: slotW, height: petH)
        mascotRect = mascotDrawRect(for: st.harness, in: mascotSlotRect, snappedLeft: snappedLeft)

        if st.phase != .idle {
            let dotSize: CGFloat = st.phase.isUrgentAttention ? 11 : 9
            let dx = snappedLeft ? (mascotRect.maxX - dotSize - 1) : (mascotRect.minX + 1)
            let dy = mascotRect.maxY - dotSize - 1
            statusDotRect = NSRect(x: dx, y: dy, width: dotSize, height: dotSize)
        } else {
            statusDotRect = .zero
        }

        if store.bubbleVisible {
            bubbleRect = computeBubbleFrame()
            closeBtnRect = NSRect(x: bubbleRect.maxX - 26, y: bubbleRect.maxY - 26, width: 18, height: 18)
            if store.pendingAlertSessions.count > 1 {
                urgentSwitchRect = NSRect(x: closeBtnRect.minX - 54, y: bubbleRect.maxY - 26, width: 48, height: 18)
            } else {
                urgentSwitchRect = .zero
            }
            progressPillRect = .zero
        } else if st.phase == .working && store.settings.showProgressPill {
            progressPillRect = computePillFrame()
            bubbleRect = .zero
            closeBtnRect = .zero
            urgentSwitchRect = .zero
        } else {
            bubbleRect = .zero
            closeBtnRect = .zero
            urgentSwitchRect = .zero
            progressPillRect = .zero
        }
    }

    private func isPointOnMascotPixels(_ point: NSPoint) -> Bool {
        guard mascotRect.contains(point) else { return false }
        let store = PetStore.shared
        let st = store.currentState
        guard let asset = spriteCache[st.harness.rawValue] else { return true }
        var nx = (point.x - mascotRect.minX) / max(1, mascotRect.width)
        if store.settings.snappedLeft {
            nx = 1.0 - nx
        }
        let nyFromTop = 1.0 - ((point.y - mascotRect.minY) / max(1, mascotRect.height))
        return asset.isOpaque(atNormalizedX: nx, normalizedYFromTop: nyFromTop)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return isInteractiveAt(viewPoint: point) ? self : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        recomputeLayout()

        let store = PetStore.shared
        let st = store.currentState
        let activeKind = st.harness
        let snappedLeft = store.settings.snappedLeft

        // 1. Subtle tight urgent glow ring inside the constant 8pt margin (zero mascot shift!)
        if st.phase.isUrgentAttention {
            let pulse = 0.5 + 0.5 * sin(pulsePhase)
            let glowColor = st.phase.badgeColor.withAlphaComponent(0.14 + 0.20 * pulse)
            let ringRect = mascotRect.insetBy(dx: -2.5 - pulse * 3.0, dy: -2.5 - pulse * 3.0)
            let ringPath = NSBezierPath(roundedRect: ringRect, xRadius: ringRect.width * 0.45, yRadius: ringRect.height * 0.35)
            glowColor.setFill()
            ringPath.fill()
            st.phase.badgeColor.withAlphaComponent(0.55 + 0.35 * pulse).setStroke()
            ringPath.lineWidth = 1.8
            ringPath.stroke()
        }

        // 2. Seamless optical cross-dissolve across active mascot weights inside a single composited shadow layer
        let activeWeights: [(kind: HarnessKind, weight: CGFloat)] = {
            let list = currentWeights
                .filter { $0.value > 0.002 }
                .sorted { a, b in
                    // Draw outgoing mascots underneath, incoming target mascot on top
                    if a.key == activeKind { return false }
                    if b.key == activeKind { return true }
                    return a.value < b.value
                }
                .map { ($0.key, $0.value) }
            return list.isEmpty ? [(activeKind, 1.0)] : list
        }()

        if let cg = NSGraphicsContext.current?.cgContext {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor(calibratedWhite: 0.0, alpha: 0.18)
            shadow.shadowBlurRadius = 1.5
            shadow.shadowOffset = NSSize(width: 0, height: -0.8)
            shadow.set()

            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            let isBlending = activeWeights.count > 1
            for entry in activeWeights {
                let drawRect = mascotDrawRect(for: entry.kind, in: mascotSlotRect, snappedLeft: snappedLeft)
                // Equal-power optical curve keeps overlapping chibi core >95.7% solid (zero desktop background flash!)
                // while non-overlapping ears/horns/tails glide smoothly between 0 and 1.
                let alpha: CGFloat
                if !isBlending {
                    alpha = 1.0
                } else {
                    let clampedW = Double(min(1.0, max(0.0, entry.weight)))
                    alpha = CGFloat(sin((Double.pi * 0.5) * pow(clampedW, 0.78)))
                }

                if let asset = spriteCache[entry.kind.rawValue] {
                    NSGraphicsContext.saveGraphicsState()
                    if snappedLeft {
                        let xform = NSAffineTransform()
                        xform.translateX(by: drawRect.minX + drawRect.maxX, yBy: 0)
                        xform.scaleX(by: -1, yBy: 1)
                        xform.concat()
                    }
                    asset.tightImage.draw(
                        in: drawRect,
                        from: .zero,
                        operation: .sourceOver,
                        fraction: alpha,
                        respectFlipped: true,
                        hints: [.interpolation: NSImageInterpolation.high]
                    )
                    NSGraphicsContext.restoreGraphicsState()
                } else {
                    let fallback = NSBezierPath(ovalIn: drawRect.insetBy(dx: 4, dy: 4))
                    entry.kind.accentColor.withAlphaComponent(0.9 * alpha).setFill()
                    fallback.fill()
                }
            }
            cg.endTransparencyLayer()
            NSGraphicsContext.restoreGraphicsState()
        }

        // 3. Compact live status dot tucked tightly at the corner of the mascot
        if !statusDotRect.isEmpty {
            let dotRect = statusDotRect
            let pulseAlpha: CGFloat = st.phase.isUrgentAttention ? (0.65 + 0.35 * (0.5 + 0.5 * sin(pulsePhase))) : 1.0
            NSColor.white.setFill()
            NSBezierPath(ovalIn: dotRect.insetBy(dx: -1.6, dy: -1.6)).fill()
            st.phase.badgeColor.withAlphaComponent(pulseAlpha).setFill()
            NSBezierPath(ovalIn: dotRect).fill()
        }

        // 4. Outgoing & active speech bubble / compact progress pill with smooth composited fade
        if !outgoingAccessory.isNone && outgoingAccessoryCurrentAlpha > 0.01 {
            drawAccessory(outgoingAccessory, alpha: outgoingAccessoryCurrentAlpha, snappedLeft: snappedLeft, isOutgoing: true)
        }
        if !activeAccessory.isNone && accessoryCurrentAlpha > 0.01 {
            drawAccessory(activeAccessory, alpha: accessoryCurrentAlpha, snappedLeft: snappedLeft, isOutgoing: false)
        }
    }

    private func drawAccessory(_ accessory: AccessoryVisual, alpha: CGFloat, snappedLeft: Bool, isOutgoing: Bool) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let clampedAlpha = min(1.0, max(0.0, alpha))
        let yOffset: CGFloat = isOutgoing ? (-2.0 * (1.0 - clampedAlpha)) : (-3.0 * (1.0 - clampedAlpha))

        NSGraphicsContext.saveGraphicsState()
        cg.setAlpha(clampedAlpha)
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        if abs(yOffset) > 0.05 {
            cg.translateBy(x: 0, y: yOffset)
        }

        switch accessory {
        case .none:
            break
        case .pill(let st):
            drawProgressPill(state: st, rect: computePillFrame(), snappedLeft: snappedLeft)
        case .bubble(let st):
            drawSpeechBubble(state: st, rect: computeBubbleFrame(), snappedLeft: snappedLeft, interactiveHover: !isOutgoing)
        }

        cg.endTransparencyLayer()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawProgressPill(state: HarnessState, rect: NSRect, snappedLeft: Bool) {
        let strokeColor = state.harness.bubbleStrokeColor
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.14)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()

        let path = NSBezierPath(roundedRect: rect, xRadius: 13, yRadius: 13)
        NSColor(calibratedWhite: 1.0, alpha: 0.94).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        strokeColor.withAlphaComponent(0.75).setStroke()
        path.lineWidth = 1.5
        path.stroke()

        let dotRect = NSRect(x: rect.minX + 9, y: rect.midY - 3.5, width: 7, height: 7)
        state.phase.badgeColor.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let label = "\(state.harness.shortName) · \(state.detail.isEmpty ? "执行中…" : state.detail)"
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.8, weight: .medium),
            .foregroundColor: strokeColor,
            .paragraphStyle: para,
        ]
        let textRect = NSRect(
            x: dotRect.maxX + 6,
            y: rect.minY + 5,
            width: rect.width - 26,
            height: 15
        )
        (label as NSString).draw(in: textRect, withAttributes: attrs)
    }

    private func drawSpeechBubble(state: HarnessState, rect: NSRect, snappedLeft: Bool, interactiveHover: Bool) {
        let strokeColor = state.phase.isUrgentAttention ? state.phase.badgeColor : state.harness.bubbleStrokeColor
        let borderWidth: CGFloat = state.phase.isUrgentAttention ? 2.5 : 2.1

        let anchorX = mascotSlotRect.midX + (snappedLeft ? 4 : -4)
        let dot1 = NSRect(x: anchorX - 5.5, y: rect.minY - 8, width: 10.5, height: 8.5)
        let dot2 = NSRect(x: anchorX - 3 + (snappedLeft ? -4 : 4), y: rect.minY - 14, width: 6.0, height: 5.0)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.18)
        shadow.shadowBlurRadius = 7
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.set()

        let bubblePath = NSBezierPath(roundedRect: rect, xRadius: 15, yRadius: 15)
        let fillColor = (interactiveHover && hoverBubble)
            ? NSColor(calibratedRed: 0.985, green: 0.99, blue: 1.0, alpha: 0.99)
            : NSColor(calibratedWhite: 1.0, alpha: 0.97)
        fillColor.setFill()
        bubblePath.fill()
        NSGraphicsContext.restoreGraphicsState()

        for dRect in [dot1, dot2] {
            let dp = NSBezierPath(ovalIn: dRect)
            NSColor.white.setFill()
            dp.fill()
            strokeColor.setStroke()
            dp.lineWidth = 1.8
            dp.stroke()
        }

        strokeColor.setStroke()
        bubblePath.lineWidth = borderWidth
        bubblePath.stroke()

        // Top badge pill (status)
        let badgeStr = state.phase.badgeText as NSString
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let badgeSize = badgeStr.size(withAttributes: badgeAttrs)
        let badgeRect = NSRect(
            x: rect.minX + 12,
            y: rect.maxY - 26,
            width: badgeSize.width + 12,
            height: 18
        )
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 9, yRadius: 9)
        state.phase.badgeColor.setFill()
        badgePath.fill()
        badgeStr.draw(
            in: NSRect(x: badgeRect.minX + 6, y: badgeRect.minY + 2, width: badgeSize.width, height: 14),
            withAttributes: badgeAttrs
        )

        let closeFrame = NSRect(x: rect.maxX - 26, y: rect.maxY - 26, width: 18, height: 18)
        let alerts = PetStore.shared.pendingAlertSessions

        let harnessTagText = (state.hostHarness == state.harness)
            ? state.harness.displayName
            : "\(state.harness.shortName) · \(state.hostHarness.shortName)"
        let harnessTag = harnessTagText as NSString
        let tagPara = NSMutableParagraphStyle()
        tagPara.lineBreakMode = .byTruncatingTail
        let tagAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: state.harness.accentColor,
            .paragraphStyle: tagPara,
        ]
        let tagX = badgeRect.maxX + 7
        let tagRightLimit = (alerts.count > 1) ? (closeFrame.minX - 58) : (closeFrame.minX - 6)
        harnessTag.draw(
            in: NSRect(x: tagX, y: rect.maxY - 24, width: max(40, tagRightLimit - tagX), height: 15),
            withAttributes: tagAttrs
        )

        if alerts.count > 1 {
            let switchFrame = NSRect(x: closeFrame.minX - 54, y: rect.maxY - 26, width: 48, height: 18)
            let idx = (alerts.firstIndex(where: {
                $0.hostHarness == state.hostHarness && $0.sessionId == state.sessionId && $0.harness == state.harness
            }) ?? alerts.firstIndex(where: {
                $0.sessionId == state.sessionId
            }) ?? 0) + 1
            let chipPath = NSBezierPath(roundedRect: switchFrame, xRadius: 9, yRadius: 9)
            NSColor(calibratedRed: 0.98, green: 0.92, blue: 0.84, alpha: 1.0).setFill()
            chipPath.fill()
            let chipStr = "\(idx)/\(alerts.count) ▸" as NSString
            let chipAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: NSColor(calibratedRed: 0.78, green: 0.36, blue: 0.05, alpha: 1.0),
            ]
            chipStr.draw(in: switchFrame.insetBy(dx: 7, dy: 2), withAttributes: chipAttrs)
        }

        // Close button ×
        let closeBg = (interactiveHover && hoverClose)
            ? NSColor(calibratedWhite: 0.86, alpha: 1.0)
            : NSColor(calibratedWhite: 0.94, alpha: 1.0)
        closeBg.setFill()
        NSBezierPath(ovalIn: closeFrame).fill()
        let xAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .bold),
            .foregroundColor: NSColor(calibratedWhite: 0.35, alpha: 1.0),
        ]
        ("×" as NSString).draw(in: NSRect(x: closeFrame.minX + 5.2, y: closeFrame.minY + 1.5, width: 12, height: 15), withAttributes: xAttrs)

        // Task Title
        let titleText = state.title.isEmpty ? state.harness.displayName : state.title
        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = .byTruncatingTail
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor(calibratedRed: 0.11, green: 0.14, blue: 0.22, alpha: 1.0),
            .paragraphStyle: titlePara,
        ]
        (titleText as NSString).draw(
            in: NSRect(x: rect.minX + 12, y: rect.maxY - 49, width: rect.width - 24, height: 18),
            withAttributes: titleAttrs
        )

        // Detail body
        let detailText = state.detail.isEmpty ? state.phase.badgeText : state.detail
        let detailPara = NSMutableParagraphStyle()
        detailPara.lineBreakMode = .byTruncatingTail
        detailPara.lineSpacing = 2
        let detailAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.2, weight: .regular),
            .foregroundColor: NSColor(calibratedRed: 0.27, green: 0.31, blue: 0.42, alpha: 1.0),
            .paragraphStyle: detailPara,
        ]
        (detailText as NSString).draw(
            in: NSRect(x: rect.minX + 12, y: rect.minY + 23, width: rect.width - 24, height: 36),
            withAttributes: detailAttrs
        )

        let hasSessionTarget = !PetStore.isVirtualSessionId(state.sessionId)
        let hostRequiresAx: Bool
        switch state.hostHarness {
        case .antigravity:
            hostRequiresAx = state.hostHarness.requiresAXForSession(sessionId: state.sessionId)
        case .dsh:
            hostRequiresAx = state.hostHarness.requiresAXForSession(sessionId: state.sessionId)
        case .glm:
            hostRequiresAx = state.hostHarness.requiresAXForSession(sessionId: state.sessionId)
        case .gpt:
            hostRequiresAx = state.hostHarness.requiresAXForSession(sessionId: state.sessionId)
        case .claude:
            hostRequiresAx = state.hostHarness.requiresAXForSession(sessionId: state.sessionId)
        }
        let needsAxGrant = hostRequiresAx && !SessionNavigator.shared.isAccessibilityGranted
        let hintStr: String
        let hintColor: NSColor
        if hasSessionTarget && needsAxGrant {
            hintStr = "右键菜单刷新「辅助功能」授权后可直达具体会话 ↗"
            hintColor = NSColor(calibratedRed: 0.85, green: 0.42, blue: 0.04, alpha: 1.0)
        } else {
            hintStr = hasSessionTarget ? "点击气泡直达该对话会话 ↗" : "点击气泡回到 \(state.hostHarness.displayName) ↗"
            hintColor = state.harness.accentColor.withAlphaComponent(0.88)
        }
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10, weight: .medium),
            .foregroundColor: hintColor,
        ]
        (hintStr as NSString).draw(
            in: NSRect(x: rect.minX + 12, y: rect.minY + 6, width: rect.width - 24, height: 14),
            withAttributes: hintAttrs
        )
    }

    // MARK: - Mouse Interactions

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let newClose = !closeBtnRect.isEmpty && closeBtnRect.contains(p)
        let newBubble = !bubbleRect.isEmpty && bubbleRect.contains(p) && !newClose
        if newClose != hoverClose || newBubble != hoverBubble {
            hoverClose = newClose
            hoverBubble = newBubble
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoverClose || hoverBubble {
            hoverClose = false
            hoverBubble = false
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        recomputeLayout()

        if !closeBtnRect.isEmpty && closeBtnRect.contains(p) {
            onDismissClicked?()
            return
        }
        if !urgentSwitchRect.isEmpty && urgentSwitchRect.contains(p) {
            onCycleUrgentClicked?()
            return
        }
        if !bubbleRect.isEmpty && bubbleRect.contains(p) {
            onBubbleClicked?()
            return
        }
        if !progressPillRect.isEmpty && progressPillRect.contains(p) {
            onBubbleClicked?()
            return
        }
        if (isPointOnMascotPixels(p) || (!statusDotRect.isEmpty && statusDotRect.contains(p))), let win = window {
            isDraggingMascot = true
            didDragMove = false
            dragStartScreenPoint = NSEvent.mouseLocation
            dragStartWindowOrigin = win.frame.origin
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingMascot, let win = window else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - dragStartScreenPoint.x
        let dy = cur.y - dragStartScreenPoint.y
        if hypot(dx, dy) > 4 {
            didDragMove = true
        }
        win.setFrameOrigin(NSPoint(x: dragStartWindowOrigin.x + dx, y: dragStartWindowOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        if isDraggingMascot {
            isDraggingMascot = false
            if didDragMove {
                onDragFinished?()
            } else {
                onMascotClicked?()
            }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard isInteractiveAt(viewPoint: p) else { return }
        onRequestContextMenu?(event)
    }
}
