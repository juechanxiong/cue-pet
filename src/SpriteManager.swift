import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Vision

enum SpriteImportMode: String {
    /// Automatically detects transparent PNG/WebP vs `#00FF00` green-screen vs white/colored/photo background.
    case smartAuto = "smart_auto"
    /// Forces Apple Vision neural foreground subject segmentation + halo decontamination (ideal even on rounded-corner screenshots).
    case forceVision = "force_vision"
    /// Chroma-key `#00FF00` green background flood-fill + 3-ring edge despill matting.
    case chromaGreen = "chroma_green"
    /// Imports image as-is without removing background (preserves existing alpha channel & tight-crops transparent margins).
    case keepOriginalAlpha = "keep_original"
}

enum SpriteImportError: LocalizedError {
    case unreadableImage(String)
    case emptyCutout
    case pngEncodeFailed

    var errorDescription: String? {
        switch self {
        case .unreadableImage(let name):
            return "无法读取图片「\(name)」。请选择常见图片格式（PNG / JPG / WebP / HEIC / GIF / TIFF / BMP）。"
        case .emptyCutout:
            return "未能在图片中识别出清晰的角色主体，请换一张主体更清晰的图片，或尝试「原样导入（不抠图）…」。"
        case .pngEncodeFailed:
            return "生成高清透明 PNG 立绘失败，请检查磁盘空间或文件权限。"
        }
    }
}

/// Manages `~/.harness-pet/sprites/<harness>.png` custom character skins and zero-CLI in-app AI/chroma cutout.
final class SpriteManager {
    static let shared = SpriteManager()

    static let supportedExtensions: [String] = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp",
    ]

    private let workQueue = DispatchQueue(label: "com.agy.harnesspet.sprite-cutout", qos: .userInitiated)

    private init() {
        let existingGuide = customSpritesDirectory.appendingPathComponent("使用说明.txt")
        if let text = try? String(contentsOf: existingGuide, encoding: .utf8),
           text.contains("HarnessPet") {
            _ = ensureCustomSpritesFolder()
        }
    }

    var customSpritesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".harness-pet/sprites", isDirectory: true)
    }

    @discardableResult
    func ensureCustomSpritesFolder() -> URL {
        let dir = customSpritesDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let readmeURL = dir.appendingPathComponent("使用说明.txt")
        let existing = try? String(contentsOf: readmeURL, encoding: .utf8)
        if existing == nil || existing?.contains("HarnessPet") == true {
            let guide = """
            CuePet 自定义角色皮肤目录（~/.harness-pet/sprites/）
            ====================================================

            推荐方式（零命令行、无需手动改名）：
            右键点击桌宠（或顶部状态栏图标）→「自定义角色皮肤…」→ 选择角色 →「上传图片（智能抠图 · 推荐）…」。
            支持任意 PNG / JPG / WebP / HEIC 等图片，自动识别透明图、白底/彩底插画（Apple Vision 神经网络抠图去白边）或 #00FF00 绿幕图，0 秒即时生效。

            手动拖入方式：
            也可以将透明背景 PNG 按以下文件名直接放入本目录（10 秒内自动热替换）：
            - antigravity.png  （Antigravity / Gemini）
            - dsh.png          （DeepSeek）
            - glm.png          （ZCode / GLM）
            - gpt.png          （GPT / Codex）
            - claude.png       （Claude）

            删除对应 PNG（或在右键菜单点「恢复默认立绘」）即可立即恢复内置默认形象。
            """
            try? guide.write(to: readmeURL, atomically: true, encoding: .utf8)
        }
        return dir
    }

    func customSpriteFile(for kind: HarnessKind) -> URL? {
        let url = customSpritesDirectory.appendingPathComponent(kind.spriteFileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func hasCustomSprite(for kind: HarnessKind) -> Bool {
        customSpriteFile(for: kind) != nil
    }

    var hasAnyCustomSprites: Bool {
        HarnessKind.allCases.contains { hasCustomSprite(for: $0) }
    }

    func removeCustomSprite(for kind: HarnessKind) {
        let url = customSpritesDirectory.appendingPathComponent(kind.spriteFileName)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func removeAllCustomSprites() {
        for kind in HarnessKind.allCases {
            removeCustomSprite(for: kind)
        }
    }

    /// Runs decoding, smart background cutout, edge decontamination, and high-DPI PNG installation off the main thread.
    func installCustomSpriteAsync(
        from sourceURL: URL,
        for kind: HarnessKind,
        mode: SpriteImportMode,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        workQueue.async {
            do {
                let installedURL = try self.installCustomSpriteSync(from: sourceURL, for: kind, mode: mode)
                DispatchQueue.main.async {
                    completion(.success(installedURL))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    /// Synchronous pipeline (safe to invoke from background queues or CLI/automated verification tests).
    @discardableResult
    func installCustomSpriteSync(
        from sourceURL: URL,
        for kind: HarnessKind,
        mode: SpriteImportMode
    ) throws -> URL {
        guard let srcCG = Self.loadOrientedCGImage(from: sourceURL, maxDimension: 1800) else {
            throw SpriteImportError.unreadableImage(sourceURL.lastPathComponent)
        }

        let pngData = try Self.processSpriteToPNGData(cgImage: srcCG, mode: mode)
        let dir = ensureCustomSpritesFolder()
        let dstURL = dir.appendingPathComponent(kind.spriteFileName)
        try pngData.write(to: dstURL, options: .atomic)
        return dstURL
    }

    // MARK: - Oriented Multi-Format Image Loader (PNG / JPG / WebP / HEIC / GIF / TIFF / BMP)

    static func loadOrientedCGImage(from url: URL, maxDimension: Int = 1800) -> CGImage? {
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           CGImageSourceGetCount(src) > 0 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            ]
            if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return thumb
            }
            if let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                return raw
            }
        }
        if let nsImg = NSImage(contentsOf: url) {
            return nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return nil
    }

    // MARK: - Unified Smart Cutout & High-DPI PNG Pipeline

    static func processSpriteToPNGData(cgImage rawCG: CGImage, mode: SpriteImportMode) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        let maxWorkDim = 1600
        let workW: Int
        let workH: Int
        if max(rawCG.width, rawCG.height) > maxWorkDim {
            if rawCG.height >= rawCG.width {
                workH = maxWorkDim
                workW = max(1, Int(round(Double(rawCG.width) * Double(maxWorkDim) / Double(rawCG.height))))
            } else {
                workW = maxWorkDim
                workH = max(1, Int(round(Double(rawCG.height) * Double(maxWorkDim) / Double(rawCG.width))))
            }
        } else {
            workW = max(1, rawCG.width)
            workH = max(1, rawCG.height)
        }

        // Draw into premultiplied RGBA buffer, then un-premultiply into straight RGBA so semi-transparent
        // source pixels and opaque pixels share one consistent color representation.
        var premulRGBA = [UInt8](repeating: 0, count: workW * workH * 4)
        guard let srcCtx = CGContext(
            data: &premulRGBA,
            width: workW,
            height: workH,
            bitsPerComponent: 8,
            bytesPerRow: workW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw SpriteImportError.pngEncodeFailed
        }
        srcCtx.interpolationQuality = .high
        srcCtx.draw(rawCG, in: CGRect(x: 0, y: 0, width: workW, height: workH))
        guard let workCG = srcCtx.makeImage() else {
            throw SpriteImportError.pngEncodeFailed
        }

        var straightRGBA = [UInt8](repeating: 0, count: workW * workH * 4)
        for p in 0..<(workW * workH) {
            let i = p * 4
            let a = Int(premulRGBA[i + 3])
            if a == 0 {
                continue
            } else if a == 255 {
                straightRGBA[i] = premulRGBA[i]
                straightRGBA[i + 1] = premulRGBA[i + 1]
                straightRGBA[i + 2] = premulRGBA[i + 2]
                straightRGBA[i + 3] = 255
            } else {
                let scale = 255.0 / Double(a)
                straightRGBA[i] = UInt8(max(0, min(255, Int(round(Double(premulRGBA[i]) * scale)))))
                straightRGBA[i + 1] = UInt8(max(0, min(255, Int(round(Double(premulRGBA[i + 1]) * scale)))))
                straightRGBA[i + 2] = UInt8(max(0, min(255, Int(round(Double(premulRGBA[i + 2]) * scale)))))
                straightRGBA[i + 3] = UInt8(a)
            }
        }

        let resolvedMode: SpriteImportMode
        if mode == .smartAuto {
            resolvedMode = detectBestPipeline(straightRGBA: straightRGBA, width: workW, height: workH)
        } else {
            resolvedMode = mode
        }

        let premulOut: [UInt8]
        switch resolvedMode {
        case .keepOriginalAlpha:
            premulOut = premulRGBA
        case .chromaGreen:
            premulOut = runChromaGreenCutout(straightRGBA: straightRGBA, width: workW, height: workH)
        case .forceVision, .smartAuto:
            premulOut = runVisionAndFloodCutout(
                workCG: workCG,
                straightRGBA: straightRGBA,
                width: workW,
                height: workH
            )
        }

        return try cropAndEncodeHighDPIPng(premulRGBA: premulOut, width: workW, height: workH, colorSpace: cs)
    }

    // MARK: - Smart Pipeline Classifier

    private static func detectBestPipeline(straightRGBA: [UInt8], width w: Int, height h: Int) -> SpriteImportMode {
        var borderTotal = 0
        var borderTransparent = 0
        var borderChromaGreen = 0

        let inspectBorderPixel = { (x: Int, y: Int) in
            borderTotal += 1
            let i = (y * w + x) * 4
            let r = Int(straightRGBA[i])
            let g = Int(straightRGBA[i + 1])
            let b = Int(straightRGBA[i + 2])
            let a = Int(straightRGBA[i + 3])
            if a <= 12 {
                borderTransparent += 1
            } else if (g - max(r, b)) > 55 && g > 115 {
                borderChromaGreen += 1
            }
        }

        for x in 0..<w {
            inspectBorderPixel(x, 0)
            if h > 1 { inspectBorderPixel(x, h - 1) }
        }
        if h > 2 {
            for y in 1..<(h - 1) {
                inspectBorderPixel(0, y)
                if w > 1 { inspectBorderPixel(w - 1, y) }
            }
        }

        guard borderTotal > 0 else { return .forceVision }

        // 1) Genuine pre-matted transparent sprite check (excludes rounded-corner macOS window screenshots,
        //    which only have ~2% transparent pixels at the 4 corners while interior background stays opaque).
        let borderTransRatio = Double(borderTransparent) / Double(borderTotal)
        if borderTransRatio >= 0.85 {
            var totalTrans = 0
            var totalOpaque = 0
            let totalPixels = w * h
            let step = max(1, totalPixels / 40_000)
            var sampled = 0
            var p = 0
            while p < totalPixels {
                sampled += 1
                let a = straightRGBA[p * 4 + 3]
                if a <= 12 {
                    totalTrans += 1
                } else if a >= 180 {
                    totalOpaque += 1
                }
                p += step
            }
            if sampled > 0 {
                let overallTransRatio = Double(totalTrans) / Double(sampled)
                if overallTransRatio >= 0.16 && totalOpaque > 0 {
                    return .keepOriginalAlpha
                }
            }
        }

        // 2) Chroma-key `#00FF00` green screen check
        let borderGreenRatio = Double(borderChromaGreen) / Double(borderTotal)
        if borderGreenRatio >= 0.50 {
            return .chromaGreen
        }

        // 3) Default: Apple Vision neural foreground matting + adaptive halo decontamination
        return .forceVision
    }

    // MARK: - Pipeline A: Apple Vision Neural Matting + White/Border Flood-Fill + Halo Decontamination

    private static func runVisionAndFloodCutout(
        workCG: CGImage,
        straightRGBA: [UInt8],
        width workW: Int,
        height workH: Int
    ) -> [UInt8] {
        let totalPixels = workW * workH

        // 1. Inspect border pixels to determine whether background is pure white or another solid/complex color
        var borderCount = 0
        var borderWhiteCount = 0
        var borderRSum = 0.0, borderGSum = 0.0, borderBSum = 0.0
        var borderOpaqueSamples: [(Int, Int, Int)] = []

        let sampleBorder = { (x: Int, y: Int) in
            let i = (y * workW + x) * 4
            let a = Int(straightRGBA[i + 3])
            if a <= 12 { return }
            borderCount += 1
            let r = Int(straightRGBA[i]), g = Int(straightRGBA[i + 1]), b = Int(straightRGBA[i + 2])
            let mn = min(r, min(g, b))
            let mx = max(r, max(g, b))
            if mn >= 242 && (mx - mn) <= 12 {
                borderWhiteCount += 1
            }
            borderRSum += Double(r)
            borderGSum += Double(g)
            borderBSum += Double(b)
            borderOpaqueSamples.append((r, g, b))
        }

        for x in 0..<workW {
            sampleBorder(x, 0)
            if workH > 1 { sampleBorder(x, workH - 1) }
        }
        if workH > 2 {
            for y in 1..<(workH - 1) {
                sampleBorder(0, y)
                if workW > 1 { sampleBorder(workW - 1, y) }
            }
        }

        let isWhiteBackground = borderCount > 0 && (Double(borderWhiteCount) / Double(borderCount) >= 0.48)
        let avgBgR = borderCount > 0 ? (borderRSum / Double(borderCount)) : 255.0
        let avgBgG = borderCount > 0 ? (borderGSum / Double(borderCount)) : 255.0
        let avgBgB = borderCount > 0 ? (borderBSum / Double(borderCount)) : 255.0

        var uniformBorderMatchCount = 0
        for (r, g, b) in borderOpaqueSamples {
            let diff = abs(Double(r) - avgBgR) + abs(Double(g) - avgBgG) + abs(Double(b) - avgBgB)
            if diff <= 36.0 {
                uniformBorderMatchCount += 1
            }
        }
        let isUniformColoredBackground = !isWhiteBackground
            && borderCount > 0
            && (Double(uniformBorderMatchCount) / Double(borderCount) >= 0.68)

        // 2. Run Apple Vision neural foreground subject mask (`macOS 14.0+`), tracking whether Vision succeeded
        var visionAlpha = [Float](repeating: 0.0, count: totalPixels)
        var hasVisionMask = false
        if #available(macOS 14.0, *) {
            do {
                let req = VNGenerateForegroundInstanceMaskRequest()
                let handler = VNImageRequestHandler(cgImage: workCG, options: [:])
                try handler.perform([req])
                if let obs = req.results?.first, !obs.allInstances.isEmpty {
                    let maskPB = try obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
                    CVPixelBufferLockBaseAddress(maskPB, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(maskPB, .readOnly) }
                    let mw = CVPixelBufferGetWidth(maskPB)
                    let mh = CVPixelBufferGetHeight(maskPB)
                    let bpr = CVPixelBufferGetBytesPerRow(maskPB)
                    let fmt = CVPixelBufferGetPixelFormatType(maskPB)
                    if let base = CVPixelBufferGetBaseAddress(maskPB), mw > 0, mh > 0 {
                        var nonZeroCount = 0
                        for y in 0..<workH {
                            let sy = min(mh - 1, y * mh / workH)
                            for x in 0..<workW {
                                let sx = min(mw - 1, x * mw / workW)
                                let v: Float
                                if fmt == kCVPixelFormatType_OneComponent32Float {
                                    let ptr = base.advanced(by: sy * bpr).assumingMemoryBound(to: Float.self)
                                    v = ptr[sx]
                                } else {
                                    let ptr = base.advanced(by: sy * bpr).assumingMemoryBound(to: UInt8.self)
                                    v = Float(ptr[sx]) / 255.0
                                }
                                let clamped = max(0, min(1, v))
                                if clamped > 0.2 { nonZeroCount += 1 }
                                visionAlpha[y * workW + x] = clamped
                            }
                        }
                        hasVisionMask = nonZeroCount > max(64, totalPixels / 500)
                    }
                }
            } catch {
                hasVisionMask = false
            }
        }

        // 3. Exterior background flood-fill (pure white or uniform solid border color + already-transparent pixels)
        let dx4 = [-1, 1, 0, 0]
        let dy4 = [0, 0, -1, 1]
        var isExtBg = [Bool](repeating: false, count: totalPixels)
        var queue = [Int]()
        queue.reserveCapacity(totalPixels / 2)

        let isPureWhitePixel = { (p: Int) -> Bool in
            let i = p * 4
            guard straightRGBA[i + 3] > 12 else { return true }
            let r = Int(straightRGBA[i]), g = Int(straightRGBA[i + 1]), b = Int(straightRGBA[i + 2])
            let mn = min(r, min(g, b))
            let mx = max(r, max(g, b))
            return mn >= 244 && (mx - mn) <= 10
        }

        let matchesExteriorBgColor = { (p: Int) -> Bool in
            let i = p * 4
            if straightRGBA[i + 3] <= 12 { return true }
            if isWhiteBackground {
                return isPureWhitePixel(p)
            }
            if isUniformColoredBackground {
                let r = Double(straightRGBA[i]), g = Double(straightRGBA[i + 1]), b = Double(straightRGBA[i + 2])
                let diff = abs(r - avgBgR) + abs(g - avgBgG) + abs(b - avgBgB)
                return diff <= (hasVisionMask ? 28.0 : 48.0)
            }
            return false
        }

        let seed = { (x: Int, y: Int) in
            let p = y * workW + x
            if !isExtBg[p] && matchesExteriorBgColor(p) {
                isExtBg[p] = true
                queue.append(p)
            }
        }

        for x in 0..<workW {
            seed(x, 0)
            if workH > 1 { seed(x, workH - 1) }
        }
        for y in 0..<workH {
            seed(0, y)
            if workW > 1 { seed(workW - 1, y) }
        }

        var head = 0
        while head < queue.count {
            let p = queue[head]; head += 1
            let x = p % workW, y = p / workW
            for k in 0..<4 {
                let nx = x + dx4[k], ny = y + dy4[k]
                if nx < 0 || nx >= workW || ny < 0 || ny >= workH { continue }
                let np = ny * workW + nx
                if !isExtBg[np] && matchesExteriorBgColor(np) {
                    // When Vision strongly asserts foreground (>= 0.80) on a non-white uniform bg, don't flood into clothes
                    if !isWhiteBackground && hasVisionMask && visionAlpha[np] >= 0.80 {
                        continue
                    }
                    isExtBg[np] = true
                    queue.append(np)
                }
            }
        }

        // 4. Fuse neural foreground mask + exterior flood-fill
        var alphaF = [Float](repeating: 0, count: totalPixels)
        if hasVisionMask {
            for p in 0..<totalPixels {
                let i = p * 4
                let srcA = Float(straightRGBA[i + 3]) / 255.0
                if srcA <= 0.02 {
                    alphaF[p] = 0.0
                    continue
                }
                let r = Int(straightRGBA[i]), g = Int(straightRGBA[i + 1]), b = Int(straightRGBA[i + 2])
                let mn = min(r, min(g, b))
                let mx = max(r, max(g, b))
                let chroma = mx - mn
                let v = visionAlpha[p]

                if isExtBg[p] && (isWhiteBackground || v < 0.72) {
                    alphaF[p] = 0.0
                } else if isWhiteBackground {
                    if v < 0.12 {
                        alphaF[p] = (mn >= 185 && chroma <= 18) ? 0.0 : (v * srcA)
                    } else if isPureWhitePixel(p) && v < 0.38 {
                        // Enclosed pure-white gap between hair strands / arms / legs
                        alphaF[p] = 0.0
                    } else if v >= 0.55 {
                        alphaF[p] = srcA
                    } else {
                        alphaF[p] = max(0.0, min(1.0, (v - 0.12) / 0.43)) * srcA
                    }
                } else {
                    // Colored / photo / dark background: trust Vision mask without nuking white hair/eyes
                    if v < 0.10 {
                        alphaF[p] = 0.0
                    } else if v >= 0.58 {
                        alphaF[p] = srcA
                    } else {
                        alphaF[p] = max(0.0, min(1.0, (v - 0.10) / 0.48)) * srcA
                    }
                }
            }
        } else {
            // Fallback when Vision is unavailable (e.g. macOS 13 or abstract pixel art): use border flood-fill
            for p in 0..<totalPixels {
                if isExtBg[p] {
                    alphaF[p] = 0.0
                } else {
                    alphaF[p] = Float(straightRGBA[p * 4 + 3]) / 255.0
                }
            }
        }

        // 5. Remove disconnected background specks while keeping main character (+ sizable detached accessories > 1.6%)
        var visited = [Bool](repeating: false, count: totalPixels)
        var comps: [[Int]] = []
        for p in 0..<totalPixels {
            if visited[p] || alphaF[p] <= 0.15 { continue }
            var comp = [Int]()
            var q = [p]
            visited[p] = true
            var qh = 0
            while qh < q.count {
                let cur = q[qh]; qh += 1
                comp.append(cur)
                let cx = cur % workW, cy = cur / workW
                for k in 0..<4 {
                    let nx = cx + dx4[k], ny = cy + dy4[k]
                    if nx < 0 || nx >= workW || ny < 0 || ny >= workH { continue }
                    let np = ny * workW + nx
                    if !visited[np] && alphaF[np] > 0.15 {
                        visited[np] = true
                        q.append(np)
                    }
                }
            }
            comps.append(comp)
        }
        if let biggest = comps.map({ $0.count }).max() {
            let minKeep = max(250, biggest / 60)
            for comp in comps where comp.count < minKeep {
                for p in comp { alphaF[p] = 0.0 }
            }
        }

        // 6. Compute boundary distance + propagate nearest background RGB for adaptive edge halo decontamination
        var dist = [UInt8](repeating: 255, count: totalPixels)
        var nearestBgIdx = [Int](repeating: -1, count: totalPixels)
        var rq = [Int]()
        rq.reserveCapacity(totalPixels / 3)
        for p in 0..<totalPixels {
            if alphaF[p] <= 0.02 {
                dist[p] = 0
                nearestBgIdx[p] = p
                rq.append(p)
            }
        }
        var rh = 0
        while rh < rq.count {
            let p = rq[rh]; rh += 1
            let d = dist[p]
            if d >= 3 { continue }
            let x = p % workW, y = p / workW
            for k in 0..<4 {
                let nx = x + dx4[k], ny = y + dy4[k]
                if nx < 0 || nx >= workW || ny < 0 || ny >= workH { continue }
                let np = ny * workW + nx
                if dist[np] > d + 1 {
                    dist[np] = d + 1
                    nearestBgIdx[np] = nearestBgIdx[p]
                    rq.append(np)
                }
            }
        }

        var outPremul = [UInt8](repeating: 0, count: totalPixels * 4)
        for p in 0..<totalPixels {
            let i = p * 4
            var a = Double(alphaF[p])
            if a <= 0.02 { continue }

            var r = Double(straightRGBA[i])
            var g = Double(straightRGBA[i + 1])
            var b = Double(straightRGBA[i + 2])

            if isWhiteBackground && dist[p] == 1 {
                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                if lum > 238 && chroma < 14 && (!hasVisionMask || visionAlpha[p] < 0.85) {
                    a *= max(0.0, (252.0 - lum) / 14.0)
                }
            }

            if a > 0.05 && a < 0.98 {
                let bgR: Double
                let bgG: Double
                let bgB: Double
                if isWhiteBackground {
                    bgR = 255.0; bgG = 255.0; bgB = 255.0
                } else if nearestBgIdx[p] >= 0 {
                    let bi = nearestBgIdx[p] * 4
                    if straightRGBA[bi + 3] > 12 {
                        bgR = Double(straightRGBA[bi])
                        bgG = Double(straightRGBA[bi + 1])
                        bgB = Double(straightRGBA[bi + 2])
                    } else {
                        bgR = avgBgR; bgG = avgBgG; bgB = avgBgB
                    }
                } else {
                    bgR = avgBgR; bgG = avgBgG; bgB = avgBgB
                }

                let invA = 1.0 / a
                let oneMinusA = 1.0 - a
                r = max(0, min(255, (r - oneMinusA * bgR) * invA))
                g = max(0, min(255, (g - oneMinusA * bgG) * invA))
                b = max(0, min(255, (b - oneMinusA * bgB) * invA))
            }

            outPremul[i] = UInt8(max(0, min(255, Int(round(r * a)))))
            outPremul[i + 1] = UInt8(max(0, min(255, Int(round(g * a)))))
            outPremul[i + 2] = UInt8(max(0, min(255, Int(round(b * a)))))
            outPremul[i + 3] = UInt8(max(0, min(255, Int(round(a * 255.0)))))
        }

        return outPremul
    }

    // MARK: - Pipeline B: Chroma-Key Green (#00FF00) Flood-Fill + 3-Ring Despill Matting

    private static func runChromaGreenCutout(
        straightRGBA rgba: [UInt8],
        width w: Int,
        height h: Int
    ) -> [UInt8] {
        let totalPixels = w * h
        var isBg = [Bool](repeating: false, count: totalPixels)
        var queue = [Int]()
        queue.reserveCapacity(totalPixels / 2)

        @inline(__always)
        func greenExcess(_ r: Int, _ g: Int, _ b: Int) -> Int {
            g - max(r, b)
        }

        let enqueue = { (x: Int, y: Int) in
            let p = y * w + x
            if !isBg[p] {
                isBg[p] = true
                queue.append(p)
            }
        }

        for x in 0..<w {
            for y in [0, max(0, h - 1)] {
                let i = (y * w + x) * 4
                if rgba[i + 3] <= 12 || greenExcess(Int(rgba[i]), Int(rgba[i + 1]), Int(rgba[i + 2])) > 30 {
                    enqueue(x, y)
                }
            }
        }
        for y in 0..<h {
            for x in [0, max(0, w - 1)] {
                let i = (y * w + x) * 4
                if rgba[i + 3] <= 12 || greenExcess(Int(rgba[i]), Int(rgba[i + 1]), Int(rgba[i + 2])) > 30 {
                    enqueue(x, y)
                }
            }
        }

        // Enclosed interior neon `#00FF00` pockets between hair/arms/legs
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                if g > 175 && greenExcess(r, g, b) > 100 && r < 115 && b < 115 {
                    enqueue(x, y)
                }
            }
        }

        let dx4 = [-1, 1, 0, 0]
        let dy4 = [0, 0, -1, 1]
        var head = 0
        while head < queue.count {
            let p = queue[head]; head += 1
            let x = p % w, y = p / w
            for k in 0..<4 {
                let nx = x + dx4[k], ny = y + dy4[k]
                if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
                let np = ny * w + nx
                if isBg[np] { continue }
                let i = np * 4
                if rgba[i + 3] <= 12 {
                    isBg[np] = true
                    queue.append(np)
                    continue
                }
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                let ge = greenExcess(r, g, b)
                if (ge > 52 && g > 110) || (ge > 72 && g > 85) {
                    isBg[np] = true
                    queue.append(np)
                }
            }
        }

        var dist = [UInt8](repeating: 255, count: totalPixels)
        var ringQ = [Int]()
        ringQ.reserveCapacity(totalPixels / 4)
        for p in 0..<totalPixels where isBg[p] {
            dist[p] = 0
            ringQ.append(p)
        }
        var rHead = 0
        while rHead < ringQ.count {
            let p = ringQ[rHead]; rHead += 1
            let d = dist[p]
            if d >= 3 { continue }
            let x = p % w, y = p / w
            for k in 0..<4 {
                let nx = x + dx4[k], ny = y + dy4[k]
                if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
                let np = ny * w + nx
                if dist[np] > d + 1 {
                    dist[np] = d + 1
                    ringQ.append(np)
                }
            }
        }

        var outPremul = [UInt8](repeating: 0, count: totalPixels * 4)
        for p in 0..<totalPixels {
            if isBg[p] { continue }
            let i = p * 4
            let r = Double(rgba[i])
            var g = Double(rgba[i + 1])
            let b = Double(rgba[i + 2])
            var a = Double(rgba[i + 3]) / 255.0

            let d = dist[p]
            if d <= 3 {
                let ref = max(r, b)
                let spill = g - ref
                if spill > 0 {
                    if d == 1 {
                        if spill >= 68 {
                            a = 0.0
                        } else if spill > 6 {
                            a *= max(0.0, min(1.0, 1.0 - (spill - 6.0) / 62.0))
                        }
                        g = min(g, ref * 0.96)
                    } else if d == 2 {
                        if spill > 12 {
                            a *= max(0.25, min(1.0, 1.0 - (spill - 12.0) / 90.0))
                        }
                        g = min(g, ref + 4.0)
                    } else if spill > 10 {
                        g = ref + (spill - 10.0) * 0.25
                    }
                }
            }

            let aa = max(0.0, min(1.0, a))
            outPremul[i] = UInt8(max(0, min(255, Int(round(r * aa)))))
            outPremul[i + 1] = UInt8(max(0, min(255, Int(round(g * aa)))))
            outPremul[i + 2] = UInt8(max(0, min(255, Int(round(b * aa)))))
            outPremul[i + 3] = UInt8(max(0, min(255, Int(round(aa * 255.0)))))
        }

        // Clean isolated dust specks (< 30px)
        var visited = [Bool](repeating: false, count: totalPixels)
        var comps: [[Int]] = []
        for p in 0..<totalPixels {
            if visited[p] || outPremul[p * 4 + 3] <= 12 { continue }
            var comp = [Int]()
            var q = [p]
            visited[p] = true
            var qh = 0
            while qh < q.count {
                let cur = q[qh]; qh += 1
                comp.append(cur)
                let cx = cur % w, cy = cur / w
                for k in 0..<4 {
                    let nx = cx + dx4[k], ny = cy + dy4[k]
                    if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
                    let np = ny * w + nx
                    if !visited[np] && outPremul[np * 4 + 3] > 12 {
                        visited[np] = true
                        q.append(np)
                    }
                }
            }
            comps.append(comp)
        }
        if let biggest = comps.map({ $0.count }).max() {
            let minKeep = max(30, biggest / 400)
            for comp in comps where comp.count < minKeep {
                for p in comp {
                    let i = p * 4
                    outPremul[i] = 0; outPremul[i + 1] = 0; outPremul[i + 2] = 0; outPremul[i + 3] = 0
                }
            }
        }

        return outPremul
    }

    // MARK: - Tight Crop & High-DPI 768px PNG Encoder

    private static func cropAndEncodeHighDPIPng(
        premulRGBA: [UInt8],
        width workW: Int,
        height workH: Int,
        colorSpace cs: CGColorSpace
    ) throws -> Data {
        var minX = workW, minY = workH, maxX = -1, maxY = -1
        for y in 0..<workH {
            for x in 0..<workW {
                if premulRGBA[(y * workW + x) * 4 + 3] > 18 {
                    if x < minX { minX = x }
                    if y < minY { minY = y }
                    if x > maxX { maxX = x }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else {
            throw SpriteImportError.emptyCutout
        }

        var mutableRGBA = premulRGBA
        guard let fullCtx = CGContext(
            data: &mutableRGBA,
            width: workW,
            height: workH,
            bitsPerComponent: 8,
            bytesPerRow: workW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let fullCG = fullCtx.makeImage() else {
            throw SpriteImportError.pngEncodeFailed
        }

        let padSrc = 4
        let rx = max(0, minX - padSrc)
        let ry = max(0, minY - padSrc)
        let rw = min(workW - rx, (maxX - minX + 1) + padSrc * 2)
        let rhCrop = min(workH - ry, (maxY - minY + 1) + padSrc * 2)
        guard rw > 0, rhCrop > 0,
              let cropped = fullCG.cropping(to: CGRect(x: rx, y: ry, width: rw, height: rhCrop)) else {
            throw SpriteImportError.emptyCutout
        }

        // Normalize height up to 768px Retina crispness (or preserve smaller clean pixel art without over-blurring if tiny,
        // still scaling up smoothly when >= 96px).
        let targetH = min(768, max(256, rhCrop))
        let innerH = max(1, targetH - 8)
        let innerW = max(1, Int(round(Double(innerH) * Double(rw) / Double(rhCrop))))
        let targetW = innerW + 8

        var finalBuf = [UInt8](repeating: 0, count: targetW * targetH * 4)
        guard let finalCtx = CGContext(
            data: &finalBuf,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw SpriteImportError.pngEncodeFailed
        }
        finalCtx.interpolationQuality = .high
        finalCtx.draw(cropped, in: CGRect(x: 4, y: 4, width: innerW, height: innerH))

        guard let finalCG = finalCtx.makeImage(),
              let pngData = NSBitmapImageRep(cgImage: finalCG).representation(using: .png, properties: [:]) else {
            throw SpriteImportError.pngEncodeFailed
        }
        return pngData
    }
}
