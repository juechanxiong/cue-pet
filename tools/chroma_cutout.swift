import AppKit
import CoreGraphics
import Foundation

// Usage: swift tools/chroma_cutout.swift <input.jpg> <output.png> [preview.png]
// Cleanly keys out flat #00FF00 chroma-key green (exterior + enclosed pockets between hair/arms/legs),
// performs anti-aliased edge alpha matting + green-spill removal, tight-crops, and saves high-DPI PNG.

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: swift tools/chroma_cutout.swift <input> <output.png> [preview.png]\n", stderr)
    exit(1)
}

let inURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outURL = URL(fileURLWithPath: CommandLine.arguments[2])
let previewURL = CommandLine.arguments.count >= 4 ? URL(fileURLWithPath: CommandLine.arguments[3]) : nil

guard let nsImg = NSImage(contentsOf: inURL),
      let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Failed to load \(inURL.path)\n", stderr)
    exit(1)
}

let w = cgImg.width
let h = cgImg.height
var rgba = [UInt8](repeating: 0, count: w * h * 4)
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: &rgba,
    width: w,
    height: h,
    bitsPerComponent: 8,
    bytesPerRow: w * 4,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("Failed to create CGContext\n", stderr)
    exit(1)
}
ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))

@inline(__always)
func idx(_ x: Int, _ y: Int) -> Int { (y * w + x) * 4 }

@inline(__always)
func greenExcess(_ r: Int, _ g: Int, _ b: Int) -> Int {
    return g - max(r, b)
}

// Step 1: Identify all chroma-key green background regions (borders + any enclosed #00FF00 pockets)
var isBg = [Bool](repeating: false, count: w * h)
var queue = [Int]()
queue.reserveCapacity(w * h / 2)

func enqueue(_ x: Int, _ y: Int) {
    let p = y * w + x
    if !isBg[p] {
        isBg[p] = true
        queue.append(p)
    }
}

// Seed 1: Border pixels that are green-dominant
for x in 0..<w {
    for y in [0, h - 1] {
        let i = idx(x, y)
        if greenExcess(Int(rgba[i]), Int(rgba[i + 1]), Int(rgba[i + 2])) > 30 {
            enqueue(x, y)
        }
    }
}
for y in 0..<h {
    for x in [0, w - 1] {
        let i = idx(x, y)
        if greenExcess(Int(rgba[i]), Int(rgba[i + 1]), Int(rgba[i + 2])) > 30 {
            enqueue(x, y)
        }
    }
}

// Seed 2: Interior enclosed pure neon chroma-key green pockets (between hair strands, arms, legs)
for y in 0..<h {
    for x in 0..<w {
        let i = idx(x, y)
        let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
        if g > 175 && greenExcess(r, g, b) > 100 && r < 115 && b < 115 {
            enqueue(x, y)
        }
    }
}

// BFS flood-fill through all green-screen pixels including JPG compression fringes
var head = 0
let dx4 = [-1, 1, 0, 0]
let dy4 = [0, 0, -1, 1]
while head < queue.count {
    let p = queue[head]
    head += 1
    let x = p % w
    let y = p / w
    for k in 0..<4 {
        let nx = x + dx4[k]
        let ny = y + dy4[k]
        if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
        let np = ny * w + nx
        if isBg[np] { continue }
        let i = np * 4
        let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
        let ge = greenExcess(r, g, b)
        // Strong chroma-green or semi-blended dark-outline-on-green background pixel
        if (ge > 52 && g > 110) || (ge > 72 && g > 85) {
            isBg[np] = true
            queue.append(np)
        }
    }
}

// Compute distance (0 = bg, 1..3 = boundary ring around bg) for targeted edge alpha-matting + despill
var dist = [UInt8](repeating: 255, count: w * h)
var ringQ = [Int]()
ringQ.reserveCapacity(w * h / 4)
for p in 0..<(w * h) {
    if isBg[p] {
        dist[p] = 0
        ringQ.append(p)
    }
}
var rHead = 0
while rHead < ringQ.count {
    let p = ringQ[rHead]
    rHead += 1
    let d = dist[p]
    if d >= 3 { continue }
    let x = p % w
    let y = p / w
    for k in 0..<4 {
        let nx = x + dx4[k]
        let ny = y + dy4[k]
        if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
        let np = ny * w + nx
        if dist[np] > d + 1 {
            dist[np] = d + 1
            ringQ.append(np)
        }
    }
}

// Step 2: Apply clean alpha & green-spill neutralization on edges
var outRGBA = [UInt8](repeating: 0, count: w * h * 4)
for p in 0..<(w * h) {
    let i = p * 4
    if isBg[p] {
        outRGBA[i] = 0; outRGBA[i + 1] = 0; outRGBA[i + 2] = 0; outRGBA[i + 3] = 0
        continue
    }
    let r = Double(rgba[i])
    var g = Double(rgba[i + 1])
    let b = Double(rgba[i + 2])
    var a: Double = 1.0

    let d = dist[p]
    if d <= 3 {
        let ref = max(r, b)
        let spill = g - ref
        if spill > 0 {
            if d == 1 {
                // Smooth anti-aliased edge feathering + full un-spill
                if spill >= 68 {
                    a = 0.0
                } else if spill > 6 {
                    a = max(0.0, min(1.0, 1.0 - (spill - 6.0) / 62.0))
                }
                // Remove green reflection from dark outline / light hair edge
                g = min(g, ref * 0.96)
            } else if d == 2 {
                if spill > 12 {
                    a = max(0.25, min(1.0, 1.0 - (spill - 12.0) / 90.0))
                }
                g = min(g, ref + 4.0)
            } else {
                // d == 3: gentle despill only (prevents JPEG 8x8 block green tint on white hair)
                if spill > 10 {
                    g = ref + (spill - 10.0) * 0.25
                }
            }
        }
    }

    // Store straight (non-premultiplied) RGBA first, then convert to premultiplied for CGContext
    let aa = max(0.0, min(1.0, a))
    outRGBA[i]     = UInt8(max(0, min(255, Int(round(r * aa)))))
    outRGBA[i + 1] = UInt8(max(0, min(255, Int(round(g * aa)))))
    outRGBA[i + 2] = UInt8(max(0, min(255, Int(round(b * aa)))))
    outRGBA[i + 3] = UInt8(max(0, min(255, Int(round(aa * 255.0)))))
}

// Step 3: Remove any tiny isolated stray dust specks (< 25px) outside main character
var visited = [Bool](repeating: false, count: w * h)
var comps: [[Int]] = []
for p in 0..<(w * h) {
    if visited[p] || outRGBA[p * 4 + 3] <= 12 { continue }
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
            if !visited[np] && outRGBA[np * 4 + 3] > 12 {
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
            outRGBA[i] = 0; outRGBA[i + 1] = 0; outRGBA[i + 2] = 0; outRGBA[i + 3] = 0
        }
    }
}

// Step 4: Tight bounding box
var minX = w, minY = h, maxX = 0, maxY = 0
for y in 0..<h {
    for x in 0..<w {
        if outRGBA[(y * w + x) * 4 + 3] > 16 {
            if x < minX { minX = x }
            if y < minY { minY = y }
            if x > maxX { maxX = x }
            if y > maxY { maxY = y }
        }
    }
}
guard maxX > minX, maxY > minY else {
    fputs("Cutout produced empty image!\n", stderr)
    exit(1)
}

guard let fullCtx = CGContext(
    data: &outRGBA,
    width: w,
    height: h,
    bitsPerComponent: 8,
    bytesPerRow: w * 4,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
), let fullCG = fullCtx.makeImage() else {
    fputs("Failed to build output CGImage\n", stderr)
    exit(1)
}

let padSrc = 4
let rx = max(0, minX - padSrc)
let ry = max(0, minY - padSrc)
let rw = min(w - rx, (maxX - minX + 1) + padSrc * 2)
let rh = min(h - ry, (maxY - minY + 1) + padSrc * 2)
guard let cropped = fullCG.cropping(to: CGRect(x: rx, y: ry, width: rw, height: rh)) else {
    fputs("Failed to crop CGImage\n", stderr)
    exit(1)
}

// Resize to crisp Retina 640px tall (preserving exact tight aspect ratio, +4px transparent pad)
let targetH = 640
let innerH = targetH - 8
let innerW = max(1, Int(round(Double(innerH) * Double(rw) / Double(rh))))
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

guard let finalCG = finalCtx.makeImage() else { exit(1) }
let rep = NSBitmapImageRep(cgImage: finalCG)
guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try pngData.write(to: outURL)
print("Saved cutout: \(outURL.lastPathComponent) (\(targetW)x\(targetH), crop=\(rw)x\(rh) from \(w)x\(h))")

// Optional split dark/light preview PNG to visually verify zero green fringe!
if let previewURL = previewURL {
    let pw = targetW * 2
    let ph = targetH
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
        // Left half: dark slate background; Right half: crisp white background
        pCtx.setFillColor(CGColor(red: 0.14, green: 0.16, blue: 0.22, alpha: 1.0))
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
