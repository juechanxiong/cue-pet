import AppKit
import CoreGraphics
import CoreImage
import Foundation
import Vision

// Usage: swift tools/vision_cutout.swift <input> <output.png> [preview.png]
// Uses Apple Vision's neural VNGenerateForegroundInstanceMaskRequest + white-background border flood-fill
// + white-fringe decontamination to produce razor-clean transparent PNGs from white-background anime art.

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: swift tools/vision_cutout.swift <input> <output.png> [preview.png]\n", stderr)
    exit(1)
}

let inURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outURL = URL(fileURLWithPath: CommandLine.arguments[2])
let previewURL = CommandLine.arguments.count >= 4 ? URL(fileURLWithPath: CommandLine.arguments[3]) : nil

guard let nsImg = NSImage(contentsOf: inURL),
      let rawCG = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Failed to load \(inURL.path)\n", stderr)
    exit(1)
}

let cs = CGColorSpaceCreateDeviceRGB()

// Downscale super-large 4K originals to max 1600px tall for fast, ultra-clean processing + supersampled 768px output
let maxWorkH = 1600
let workW: Int
let workH: Int
if rawCG.height > maxWorkH {
    workH = maxWorkH
    workW = max(1, Int(round(Double(rawCG.width) * Double(maxWorkH) / Double(rawCG.height))))
} else {
    workW = rawCG.width
    workH = rawCG.height
}

var srcRGBA = [UInt8](repeating: 0, count: workW * workH * 4)
guard let srcCtx = CGContext(
    data: &srcRGBA,
    width: workW,
    height: workH,
    bitsPerComponent: 8,
    bytesPerRow: workW * 4,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { exit(1) }
srcCtx.interpolationQuality = .high
srcCtx.draw(rawCG, in: CGRect(x: 0, y: 0, width: workW, height: workH))
guard let workCG = srcCtx.makeImage() else { exit(1) }

// Step 1: Apple Vision neural foreground subject matting
var visionAlpha = [Float](repeating: 1.0, count: workW * workH)
do {
    let req = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: workCG, options: [:])
    try handler.perform([req])
    if let obs = req.results?.first {
        let maskPB = try obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
        CVPixelBufferLockBaseAddress(maskPB, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(maskPB, .readOnly) }
        let mw = CVPixelBufferGetWidth(maskPB)
        let mh = CVPixelBufferGetHeight(maskPB)
        let bpr = CVPixelBufferGetBytesPerRow(maskPB)
        let fmt = CVPixelBufferGetPixelFormatType(maskPB)
        if let base = CVPixelBufferGetBaseAddress(maskPB) {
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
                    visionAlpha[y * workW + x] = max(0, min(1, v))
                }
            }
        }
    } else {
        fputs("Warning: Vision found no foreground instance for \(inURL.lastPathComponent)\n", stderr)
    }
} catch {
    fputs("Vision error: \(error)\n", stderr)
}

// Step 2: Border pure-white flood-fill (catches exact exterior crisp white pixels & eliminates ground shadow outside Vision mask)
var isExtWhite = [Bool](repeating: false, count: workW * workH)
var queue = [Int]()
queue.reserveCapacity(workW * workH / 2)

@inline(__always)
func isPureWhite(_ p: Int) -> Bool {
    let i = p * 4
    let r = Int(srcRGBA[i]), g = Int(srcRGBA[i + 1]), b = Int(srcRGBA[i + 2])
    let mn = min(r, min(g, b))
    let mx = max(r, max(g, b))
    return mn >= 244 && (mx - mn) <= 10
}

func seed(_ x: Int, _ y: Int) {
    let p = y * workW + x
    if !isExtWhite[p] && isPureWhite(p) {
        isExtWhite[p] = true
        queue.append(p)
    }
}

for x in 0..<workW { seed(x, 0); seed(x, workH - 1) }
for y in 0..<workH { seed(0, y); seed(workW - 1, y) }

let dx4 = [-1, 1, 0, 0]
let dy4 = [0, 0, -1, 1]
var head = 0
while head < queue.count {
    let p = queue[head]; head += 1
    let x = p % workW, y = p / workW
    for k in 0..<4 {
        let nx = x + dx4[k], ny = y + dy4[k]
        if nx < 0 || nx >= workW || ny < 0 || ny >= workH { continue }
        let np = ny * workW + nx
        if !isExtWhite[np] && isPureWhite(np) {
            isExtWhite[np] = true
            queue.append(np)
        }
    }
}

// Step 3: Fuse Vision neural mask + exterior pure-white cutout:
// - If Vision says background (< 0.15) AND pixel is light/gray shadow (minRGB >= 195, low chroma): definitely background!
// - If pixel is exterior pure white (isExtWhite) AND Vision < 0.72: definitely background!
// - If pixel is interior pure white (enclosed gap between hair/arms/legs) AND Vision < 0.30: cleanly transparent!
// - Otherwise trust Vision's smooth alpha, boosting solid non-white foreground pixels inside Vision > 0.35 to crisp alpha
//   so delicate hair wisps & light-colored foreground details are never faded or eaten!
var alphaF = [Float](repeating: 0, count: workW * workH)
for p in 0..<(workW * workH) {
    let i = p * 4
    let r = Int(srcRGBA[i]), g = Int(srcRGBA[i + 1]), b = Int(srcRGBA[i + 2])
    let mn = min(r, min(g, b))
    let mx = max(r, max(g, b))
    let chroma = mx - mn
    let v = visionAlpha[p]

    if isExtWhite[p] {
        // Exterior pure white canvas — always background!
        alphaF[p] = 0.0
    } else if v < 0.12 {
        // Vision strongly says background (catches faint gray ground shadows under boots and detached bg smudges)
        if mn >= 185 && chroma <= 18 {
            alphaF[p] = 0.0
        } else {
            // Colored/dark fine tip (e.g. thin floating ribbon tip or hair strand Vision missed slightly)
            alphaF[p] = v
        }
    } else if isPureWhite(p) && v < 0.38 {
        // Enclosed pure-white background gap between hair strands / arms / legs that Vision identifies as background
        alphaF[p] = 0.0
    } else {
        // Solid foreground! Keep Vision's smooth boundary alpha for near-white fringes, boost interior solid art
        if v >= 0.55 {
            alphaF[p] = 1.0
        } else {
            // Smooth transition ramp on edge pixels
            alphaF[p] = max(0.0, min(1.0, (v - 0.12) / 0.43))
        }
    }
}

// Step 4: Clean any stray tiny disconnected specks (like floating snowflakes/stars far from main body)
// Keep ONLY the main connected character component (plus any sizable component > 1.2% of main area)
var visited = [Bool](repeating: false, count: workW * workH)
var comps: [[Int]] = []
for p in 0..<(workW * workH) {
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
    let minKeep = max(400, biggest / 60)
    for comp in comps where comp.count < minKeep {
        for p in comp { alphaF[p] = 0.0 }
    }
}

// Step 5: White-fringe decontamination on 1-2px semi-transparent boundary pixels
// Since source background is pure white (255,255,255), observed pixel C = a * C_fg + (1-a) * 255
// => C_fg = clamp((C - (1-a)*255) / a, 0, 255). Also feather 1px opaque pixels directly bordering transparent bg if very bright!
var dist = [UInt8](repeating: 255, count: workW * workH)
var rq = [Int]()
rq.reserveCapacity(workW * workH / 3)
for p in 0..<(workW * workH) {
    if alphaF[p] <= 0.02 {
        dist[p] = 0
        rq.append(p)
    }
}
var rh = 0
while rh < rq.count {
    let p = rq[rh]; rh += 1
    let d = dist[p]
    if d >= 2 { continue }
    let x = p % workW, y = p / workW
    for k in 0..<4 {
        let nx = x + dx4[k], ny = y + dy4[k]
        if nx < 0 || nx >= workW || ny < 0 || ny >= workH { continue }
        let np = ny * workW + nx
        if dist[np] > d + 1 {
            dist[np] = d + 1
            rq.append(np)
        }
    }
}

var outRGBA = [UInt8](repeating: 0, count: workW * workH * 4)
for p in 0..<(workW * workH) {
    let i = p * 4
    var a = Double(alphaF[p])
    if a <= 0.02 { continue }

    var r = Double(srcRGBA[i])
    var g = Double(srcRGBA[i + 1])
    var b = Double(srcRGBA[i + 2])

    // If a 1px boundary pixel is almost pure white anti-alias fringe bordering bg, soften its alpha smoothly
    if dist[p] == 1 {
        let lum = 0.299 * r + 0.587 * g + 0.114 * b
        let chroma = max(r, max(g, b)) - min(r, min(g, b))
        if lum > 238 && chroma < 14 && visionAlpha[p] < 0.85 {
            a *= max(0.0, (252.0 - lum) / 14.0)
        }
    }

    // Un-blend white background from partially transparent edges (removes white halo on dark wallpapers!)
    if a > 0.05 && a < 0.98 {
        let invA = 1.0 / a
        let bgContrib = (1.0 - a) * 255.0
        r = max(0, min(255, (r - bgContrib) * invA))
        g = max(0, min(255, (g - bgContrib) * invA))
        b = max(0, min(255, (b - bgContrib) * invA))
    }

    outRGBA[i]     = UInt8(max(0, min(255, Int(round(r * a)))))
    outRGBA[i + 1] = UInt8(max(0, min(255, Int(round(g * a)))))
    outRGBA[i + 2] = UInt8(max(0, min(255, Int(round(b * a)))))
    outRGBA[i + 3] = UInt8(max(0, min(255, Int(round(a * 255.0)))))
}

// Step 6: Tight crop + supersampled crisp 768px tall PNG
var minX = workW, minY = workH, maxX = 0, maxY = 0
for y in 0..<workH {
    for x in 0..<workW {
        if outRGBA[(y * workW + x) * 4 + 3] > 20 {
            if x < minX { minX = x }
            if y < minY { minY = y }
            if x > maxX { maxX = x }
            if y > maxY { maxY = y }
        }
    }
}
guard maxX > minX, maxY > minY else {
    fputs("Cutout empty!\n", stderr)
    exit(1)
}

guard let fullCtx = CGContext(
    data: &outRGBA,
    width: workW,
    height: workH,
    bitsPerComponent: 8,
    bytesPerRow: workW * 4,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
), let fullCG = fullCtx.makeImage() else { exit(1) }

let padSrc = 4
let rx = max(0, minX - padSrc)
let ry = max(0, minY - padSrc)
let rw = min(workW - rx, (maxX - minX + 1) + padSrc * 2)
let rhCrop = min(workH - ry, (maxY - minY + 1) + padSrc * 2)
guard let cropped = fullCG.cropping(to: CGRect(x: rx, y: ry, width: rw, height: rhCrop)) else { exit(1) }

let targetH = 768
let innerH = targetH - 8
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
) else { exit(1) }
finalCtx.interpolationQuality = .high
finalCtx.draw(cropped, in: CGRect(x: 4, y: 4, width: innerW, height: innerH))

guard let finalCG = finalCtx.makeImage(),
      let pngData = NSBitmapImageRep(cgImage: finalCG).representation(using: .png, properties: [:]) else { exit(1) }

try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try pngData.write(to: outURL)
print("Saved: \(outURL.lastPathComponent) (\(targetW)x\(targetH), aspect=\(String(format: "%.2f", Double(targetW)/Double(targetH))))")

if let previewURL = previewURL {
    let pw = targetW * 2, ph = targetH
    var prevBuf = [UInt8](repeating: 0, count: pw * ph * 4)
    if let pCtx = CGContext(
        data: &prevBuf,
        width: pw,
        height: ph,
        bitsPerComponent: 8,
        bytesPerRow: pw * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) {
        pCtx.setFillColor(CGColor(red: 0.13, green: 0.15, blue: 0.21, alpha: 1.0))
        pCtx.fill(CGRect(x: 0, y: 0, width: targetW, height: ph))
        pCtx.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0))
        pCtx.fill(CGRect(x: targetW, y: 0, width: targetW, height: ph))
        pCtx.draw(finalCG, in: CGRect(x: 0, y: 0, width: targetW, height: ph))
        pCtx.draw(finalCG, in: CGRect(x: targetW, y: 0, width: targetW, height: ph))
        if let pCG = pCtx.makeImage(),
           let pData = NSBitmapImageRep(cgImage: pCG).representation(using: .png, properties: [:]) {
            try FileManager.default.createDirectory(at: previewURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try pData.write(to: previewURL)
        }
    }
}
