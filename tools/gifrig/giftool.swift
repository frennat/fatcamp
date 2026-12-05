// giftool -- tiny ImageIO helper for the gifrig pipeline (no third-party deps).
//
//   giftool gif   <out.gif> <delays,csv seconds> <frame.png>...   assemble looping GIF
//   giftool extract <in.gif> <index> <out.png>                    pull one frame out of a GIF
//   giftool info  <in.gif>                                        frame count / size / delays
//   giftool sheet <out.png> <cols> <cell px> <label=path.gif|png>... contact sheet (mid frame of each GIF)
//
// GIF writing: frames are quantised here to ONE shared palette (median cut, no dithering) so that the
// encoder sees identical colours frame to frame. Pixels unchanged from the previous frame are written as
// transparent, which makes LZW collapse static areas (background, bench, floor) to almost nothing.
import Foundation
import ImageIO
import CoreGraphics
import CoreText
import UniformTypeIdentifiers

func die(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

func loadCG(_ path: String, index: Int = 0) -> CGImage {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, index, nil) else { die("cannot read \(path)") }
    return img
}

func rgba(_ img: CGImage) -> [UInt8] {
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    buf.withUnsafeMutableBytes { p in
        let ctx = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return buf
}

// ---------------------------------------------------------------- median-cut palette
struct Box { var px: [UInt32] }
func medianCut(_ samples: [UInt32], _ n: Int) -> [(UInt8, UInt8, UInt8)] {
    var boxes = [Box(px: samples)]
    func range(_ b: Box) -> (Int, Int) {   // (channel, extent)
        var lo = [255, 255, 255], hi = [0, 0, 0]
        for c in b.px { let v = [Int(c >> 16 & 255), Int(c >> 8 & 255), Int(c & 255)]
            for i in 0..<3 { lo[i] = min(lo[i], v[i]); hi[i] = max(hi[i], v[i]) } }
        var best = 0; for i in 1..<3 where hi[i] - lo[i] > hi[best] - lo[best] { best = i }
        return (best, hi[best] - lo[best])
    }
    while boxes.count < n {
        // split the box with the largest (extent * sqrt(count))
        var bi = -1; var bs = 0.0; var bch = 0
        for (i, b) in boxes.enumerated() where b.px.count > 1 {
            let (ch, ext) = range(b); let s = Double(ext) * Double(b.px.count).squareRoot()
            if s > bs { bs = s; bi = i; bch = ch }
        }
        if bi < 0 || bs == 0 { break }
        let sh = UInt32(16 - 8 * bch)
        var px = boxes[bi].px; px.sort { ($0 >> sh & 255) < ($1 >> sh & 255) }
        let m = px.count / 2
        boxes[bi] = Box(px: Array(px[..<m])); boxes.append(Box(px: Array(px[m...])))
    }
    return boxes.map { b in
        var r = 0, g = 0, bl = 0
        for c in b.px { r += Int(c >> 16 & 255); g += Int(c >> 8 & 255); bl += Int(c & 255) }
        let k = max(1, b.px.count)
        return (UInt8(r / k), UInt8(g / k), UInt8(bl / k))
    }
}

func writeGIF(out: String, delays: [Double], frames: [String]) {
    let imgs = frames.map { loadCG($0) }
    let w = imgs[0].width, h = imgs[0].height
    let pix = imgs.map { rgba($0) }
    // palette from a subsample of every frame (255 colours; index 255 reserved for "unchanged")
    var samples: [UInt32] = []
    for p in pix { var i = 0; while i < p.count { samples.append(UInt32(p[i]) << 16 | UInt32(p[i+1]) << 8 | UInt32(p[i+2])); i += 4 * 3 } }
    var pal = medianCut(samples, 255)
    while pal.count < 256 { pal.append((0, 0, 0)) }
    // nearest-colour lookup with a 5-bit cache
    var cache = [Int16](repeating: -1, count: 32768)
    func nearest(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> UInt8 {
        let key = Int(r >> 3) << 10 | Int(g >> 3) << 5 | Int(b >> 3)
        if cache[key] >= 0 { return UInt8(cache[key]) }
        var best = 0, bd = Int.max
        for i in 0..<255 { let p = pal[i]
            let dr = Int(p.0) - Int(r), dg = Int(p.1) - Int(g), db = Int(p.2) - Int(b)
            let d = 3 * dr * dr + 4 * dg * dg + 2 * db * db
            if d < bd { bd = d; best = i } }
        cache[key] = Int16(best); return UInt8(best)
    }
    let idx: [[UInt8]] = pix.map { p in (0..<(w * h)).map { i in nearest(p[4*i], p[4*i+1], p[4*i+2]) } }

    // --- hand-rolled GIF89a (ImageIO's GIF writer re-quantises/dithers every frame and cannot express
    //     inter-frame transparency, so we encode ourselves; ImageIO is still used to read PNGs/GIFs).
    var d = Data()
    func u16(_ v: Int) { d.append(UInt8(v & 255)); d.append(UInt8(v >> 8 & 255)) }
    d.append(contentsOf: Array("GIF89a".utf8)); u16(w); u16(h)
    d.append(0xF7); d.append(255); d.append(0)  // global table, 8 bits, 256 entries; bg index 255
    for p in pal { d.append(p.0); d.append(p.1); d.append(p.2) }
    d.append(contentsOf: [0x21, 0xFF, 0x0B] + Array("NETSCAPE2.0".utf8) + [3, 1, 0, 0, 0])  // loop forever
    // Pixels whose colour is within `tol` (per channel) of what is already on screen are left transparent.
    // Compared against the composited canvas, not the previous source frame, so error never accumulates.
    let tol = Int(ProcessInfo.processInfo.environment["GIF_TOL"] ?? "7")!
    func close(_ a: UInt8, _ b: UInt8) -> Bool {
        if a == b { return true }
        let p = pal[Int(a)], q = pal[Int(b)]
        // flat dark background shows tiny residues, so be strict there
        let lum = min(Int(p.0) + Int(p.1) + Int(p.2), Int(q.0) + Int(q.1) + Int(q.2)) / 3
        let t = lum < 60 ? 1 : tol
        return abs(Int(p.0) - Int(q.0)) <= t && abs(Int(p.1) - Int(q.1)) <= t && abs(Int(p.2) - Int(q.2)) <= t
    }
    var canvas: [UInt8]? = nil
    for (fi, cur) in idx.enumerated() {
        var frame = cur
        var x0 = 0, y0 = 0, x1 = w - 1, y1 = h - 1
        var transparent = false
        if var cv = canvas {  // crop to changed rect, mark unchanged pixels transparent
            x0 = w; y0 = h; x1 = -1; y1 = -1
            for y in 0..<h { for x in 0..<w {
                let i = y*w+x
                if close(cur[i], cv[i]) { frame[i] = 255 }
                else { cv[i] = cur[i]; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) } } }
            if x1 < 0 { x0 = 0; y0 = 0; x1 = 0; y1 = 0 }
            canvas = cv
            transparent = true
        } else { canvas = cur }
        let cs = Int((delays[min(fi, delays.count - 1)] * 100).rounded())
        d.append(contentsOf: [0x21, 0xF9, 4, UInt8(1 << 2 | (transparent ? 1 : 0))]); u16(cs); d.append(255); d.append(0)
        let fw = x1 - x0 + 1, fh = y1 - y0 + 1
        d.append(0x2C); u16(x0); u16(y0); u16(fw); u16(fh); d.append(0)
        var sub = [UInt8](); sub.reserveCapacity(fw * fh)
        for y in y0...y1 { for x in x0...x1 { sub.append(frame[y*w+x]) } }
        d.append(8); lzw(sub, into: &d); d.append(0)
    }
    d.append(0x3B)
    try! d.write(to: URL(fileURLWithPath: out))
}

func lzw(_ data: [UInt8], into out: inout Data) {
    let clear = 256, eoi = 257
    var dict = [Int: Int](); var next = 258; var size = 9
    var bits = 0, nbits = 0
    var block = [UInt8]()
    func emit(_ code: Int) {
        bits |= code << nbits; nbits += size
        while nbits >= 8 { block.append(UInt8(bits & 255)); bits >>= 8; nbits -= 8
            if block.count == 255 { out.append(255); out.append(contentsOf: block); block.removeAll() } }
    }
    emit(clear)
    var cur = Int(data[0])
    for i in 1..<data.count {
        let k = Int(data[i]); let key = cur << 8 | k
        if let c = dict[key] { cur = c; continue }
        emit(cur)
        if next < 4096 { dict[key] = next; next += 1; if next > (1 << size) && size < 12 { size += 1 } }
        else { emit(clear); dict.removeAll(); next = 258; size = 9 }
        cur = k
    }
    emit(cur); emit(eoi)
    if nbits > 0 { block.append(UInt8(bits & 255)) }
    if !block.isEmpty { out.append(UInt8(block.count)); out.append(contentsOf: block) }
}

func savePNG(_ img: CGImage, _ path: String) {
    let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, img, nil); CGImageDestinationFinalize(dst)
}

func frameCount(_ path: String) -> Int {
    CGImageSourceGetCount(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)!)
}

let a = CommandLine.arguments
guard a.count >= 2 else { die("usage: giftool gif|extract|info|sheet ...") }
switch a[1] {
case "gif":
    let delays = a[3].split(separator: ",").map { Double($0)! }
    writeGIF(out: a[2], delays: delays, frames: Array(a[4...]))
case "gif-imageio":  // plain CGImageDestination encoder, kept for comparison
    let delays = a[3].split(separator: ",").map { Double($0)! }
    let fr = Array(a[4...])
    let dst = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[2]) as CFURL, UTType.gif.identifier as CFString, fr.count, nil)!
    CGImageDestinationSetProperties(dst, [kCGImagePropertyGIFDictionary as String: [kCGImagePropertyGIFLoopCount as String: 0]] as CFDictionary)
    for (i, f) in fr.enumerated() {
        CGImageDestinationAddImage(dst, loadCG(f), [kCGImagePropertyGIFDictionary as String:
            [kCGImagePropertyGIFDelayTime as String: delays[min(i, delays.count - 1)]]] as CFDictionary)
    }
    CGImageDestinationFinalize(dst)
case "extract":
    savePNG(loadCG(a[2], index: Int(a[3])!), a[4])
case "info":
    let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: a[2]) as CFURL, nil)!
    let n = CGImageSourceGetCount(src); var tot = 0.0
    for i in 0..<n { if let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [String: Any],
                        let g = p[kCGImagePropertyGIFDictionary as String] as? [String: Any] {
        tot += (g[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double) ?? 0 } }
    let img = loadCG(a[2])
    print("frames=\(n) size=\(img.width)x\(img.height) loop_s=\(String(format: "%.2f", tot))")
case "sheet":
    let cols = Int(a[3])!, cell = Int(a[4])!
    let items = a[5...].map { s -> (String, String) in let p = s.split(separator: "=", maxSplits: 1); return (String(p[0]), String(p[1])) }
    let rows = (items.count + cols - 1) / cols
    let lab = 30, gap = 8
    let W = cols * cell + (cols + 1) * gap, H = rows * (cell + lab) + (rows + 1) * gap
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: 0.055, green: 0.055, blue: 0.065, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 15, nil)
    for (i, it) in items.enumerated() {
        let c = i % cols, r = i / cols
        let x = gap + c * (cell + gap), yTop = gap + r * (cell + lab + gap)
        let y = H - yTop - cell
        let img = it.1.hasSuffix(".gif") ? loadCG(it.1, index: frameCount(it.1) / 2) : loadCG(it.1)
        ctx.draw(img, in: CGRect(x: x, y: y, width: cell, height: cell))
        let attr: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(srgbRed: 0.92, green: 0.92, blue: 0.94, alpha: 1)]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: it.0, attributes: attr))
        ctx.textPosition = CGPoint(x: x + 4, y: y - 21); CTLineDraw(line, ctx)
    }
    savePNG(ctx.makeImage()!, a[2])
default: die("unknown command \(a[1])")
}
