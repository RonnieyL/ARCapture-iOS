import Foundation
import ImageIO
import CoreGraphics

/// On-device counterpart of tools/probe_hdri.py. It merges exposure brackets,
/// projects each captured view using its ARKit pose/intrinsics, and writes RGBE Radiance HDR.
enum ProbeHDRIProcessor {
    private static let linearize: [Float] = (0...255).map { pow(Float($0) / 255, 2.2) }
    private struct Shot {
        let image: String
        let target: Int
        let ev: Double
        let exposureOffset: Double
        let pose: [Double]
        let intrinsics: [Double]
        let imageWH: [Int]
    }

    private struct Raster {
        let width: Int
        let height: Int
        var rgb: [Float]
        subscript(_ x: Int, _ y: Int, _ c: Int) -> Float {
            get { rgb[(y * width + x) * 3 + c] }
            set { rgb[(y * width + x) * 3 + c] = newValue }
        }
    }

    /// Decodes our Radiance RGBE output directly because ImageIO on iOS doesn't
    /// provide a reliable CGImage decoder for .hdr files.
    static func loadHDRImage(at url: URL) -> CGImage? {
        guard let hdr = loadHDRPixels(at: url) else { return nil }
        return makeImage(width: hdr.width, height: hdr.height, rgba: hdr.rgba)
    }

    /// Width of a Radiance file without decoding it (0 if unreadable).
    static func hdrWidth(at url: URL) -> Int {
        guard let h = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? h.close() }
        let head = h.readData(ofLength: 256)
        guard let text = String(data: head, encoding: .isoLatin1), let r = text.range(of: "+X ") else { return 0 }
        return Int(text[r.upperBound...].prefix { $0.isNumber }) ?? 0
    }

    /// Linear RGBA float pixels (alpha 1) of a Radiance RGBE file, top row first.
    static func loadHDRPixels(at url: URL) -> (width: Int, height: Int, rgba: [Float])? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let bytes = [UInt8](data)
        guard let separator = bytes.indices.dropLast().first(where: { bytes[$0] == 10 && bytes[$0 + 1] == 10 }) else { return nil }
        var cursor = separator + 2
        let lineStart = cursor
        while cursor < bytes.count && bytes[cursor] != 10 { cursor += 1 }
        guard cursor > lineStart,
              let resolution = String(bytes: bytes[lineStart..<cursor], encoding: .ascii) else { return nil }
        let fields = resolution.split(separator: " ")
        guard fields.count == 4, fields[0] == "-Y", let height = Int(fields[1]),
              fields[2] == "+X", let width = Int(fields[3]), width > 0, height > 0 else { return nil }
        cursor += 1
        var rgba = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            guard cursor + 4 <= bytes.count else { return nil }
            let rle = bytes[cursor] == 2 && bytes[cursor + 1] == 2 && bytes[cursor + 2] & 0x80 == 0
                && (Int(bytes[cursor + 2]) << 8 | Int(bytes[cursor + 3])) == width
            if rle {
                cursor += 4
                var channels = [[UInt8]](repeating: [UInt8](repeating: 0, count: width), count: 4)
                for c in 0..<4 {
                    var x = 0
                    while x < width {
                        guard cursor < bytes.count else { return nil }
                        let code = Int(bytes[cursor]); cursor += 1
                        guard code != 0 else { return nil }
                        if code > 128 {
                            let count = code - 128
                            guard cursor < bytes.count, x + count <= width else { return nil }
                            let value = bytes[cursor]; cursor += 1
                            for j in 0..<count { channels[c][x + j] = value }
                            x += count
                        } else {
                            guard cursor + code <= bytes.count, x + code <= width else { return nil }
                            for j in 0..<code { channels[c][x + j] = bytes[cursor + j] }
                            cursor += code; x += code
                        }
                    }
                }
                for x in 0..<width { storeRGBE(channels.map { $0[x] }, into: &rgba, pixel: y * width + x) }
            } else {
                guard cursor + width * 4 <= bytes.count else { return nil }
                for x in 0..<width {
                    let i = cursor + x * 4
                    storeRGBE([bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]], into: &rgba, pixel: y * width + x)
                }
                cursor += width * 4
            }
        }
        return (width, height, rgba)
    }

    private static func makeImage(width: Int, height: Int, rgba: [Float]) -> CGImage? {
        let pixelData = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        if let provider = CGDataProvider(data: pixelData as CFData),
           let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) {
            let info = CGBitmapInfo.floatComponents.union(.byteOrder32Little)
                .union(CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue))
            if let hdrImage = CGImage(width: width, height: height, bitsPerComponent: 32, bitsPerPixel: 128,
                                      bytesPerRow: width * 16, space: colorSpace, bitmapInfo: info,
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
                return hdrImage
            }
        }
        // Some iOS/Core Graphics versions reject float-component CGImages. Retain usable
        // environment lighting with a tone-mapped 8-bit panorama rather than failing entirely.
        var rgba8 = [UInt8](repeating: 255, count: width * height * 4)
        for p in 0..<(width * height) {
            for c in 0..<3 {
                let linear = max(0, rgba[p * 4 + c])
                let mapped = pow(linear / (1 + linear), 1 / 2.2)
                rgba8[p * 4 + c] = UInt8(max(0, min(255, Int(mapped * 255))))
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba8) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func storeRGBE(_ pixel: [UInt8], into rgba: inout [Float], pixel index: Int) {
        let e = pixel[3]
        guard e > 0 else { rgba[index * 4] = 0; rgba[index * 4 + 1] = 0; rgba[index * 4 + 2] = 0; return }
        let scale = pow(2.0, Double(e) - 136.0)
        rgba[index * 4] = Float((Double(pixel[0]) + 0.5) * scale)
        rgba[index * 4 + 1] = Float((Double(pixel[1]) + 0.5) * scale)
        rgba[index * 4 + 2] = Float((Double(pixel[2]) + 0.5) * scale)
    }

    /// Panorama width the app renders with. Older probes (256 wide) are rebuilt on first use.
    static let panoramaWidth = 512

    static func generate(in probeFolder: URL, width: Int = ProbeHDRIProcessor.panoramaWidth) throws {
        let framesURL = probeFolder.appendingPathComponent("frames.jsonl")
        let lines = try String(contentsOf: framesURL, encoding: .utf8).split(whereSeparator: \.isNewline)
        var shots: [Shot] = []
        for line in lines {
            guard let d = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let image = d["image"] as? String, let target = d["target"] as? Int,
                  let ev = d["ev"] as? Double, let pose = d["pose_c2w"] as? [Double], pose.count == 16,
                  let k = d["intrinsics"] as? [Double], k.count == 9,
                  let wh = d["image_wh"] as? [Int], wh.count == 2 else { continue }
            shots.append(Shot(image: image, target: target, ev: ev,
                              exposureOffset: d["exposure_offset"] as? Double ?? ev,
                              pose: pose, intrinsics: k, imageWH: wh))
        }
        guard !shots.isEmpty else { throw NSError(domain: "ProbeHDRI", code: 1, userInfo: [NSLocalizedDescriptionKey: "No probe frames found"]) }

        let h = width / 2
        var accum = [Double](repeating: 0, count: width * h * 3)
        var weights = [Double](repeating: 0, count: width * h)
        let grouped = Dictionary(grouping: shots, by: \.target)
        for group in grouped.values {
            try project(group.sorted { $0.ev > $1.ev }, folder: probeFolder, width: width, height: h, accum: &accum, weights: &weights)
        }
        fillGaps(width: width, height: h, accum: &accum, weights: &weights, iterations: 32)
        let out = encodeRadiance(width: width, height: h, accum: accum, weights: weights)
        try out.write(to: probeFolder.appendingPathComponent("probe.hdr"), options: .atomic)
        try writePreview(width: width, height: h, accum: accum, weights: weights,
                         to: probeFolder.appendingPathComponent("probe_preview.png"))

        // Light sources and floor material, for the renderer and for offline use.
        let analysis = SceneLightAnalysis.analyze(width: width, height: h, accum: accum, weights: weights)
        let json = try JSONSerialization.data(withJSONObject: analysis.json, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: probeFolder.appendingPathComponent("scene_lighting.json"), options: .atomic)
    }

    private static func writePreview(width: Int, height: Int, accum: [Double], weights: [Double], to url: URL) throws {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for p in 0..<(width * height) {
            let w = max(weights[p], 1e-8)
            for c in 0..<3 {
                let linear = max(0, accum[p * 3 + c] / w)
                let display = pow(linear / (1 + linear), 1 / 2.2)
                pixels[p * 4 + c] = UInt8(max(0, min(255, Int(display * 255))))
            }
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: cs,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "ProbeHDRI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not create probe preview image"])
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "ProbeHDRI", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not write probe preview image"])
        }
    }

    private static func project(_ shots: [Shot], folder: URL, width: Int, height: Int,
                                accum: inout [Double], weights: inout [Double]) throws {
        let valid = shots.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.image).path) }
        guard let reference = valid.first else { return }
        var images: [(Shot, Raster)] = []
        for shot in valid {
            if let image = loadRaster(folder.appendingPathComponent(shot.image), maxWidth: 256) { images.append((shot, image)) }
        }
        guard !images.isEmpty else { return }
        var scales = [Double](repeating: 1, count: images.count)
        if images.count > 1 {
            for i in 1..<images.count {
                let ratio = measuredRatio(bright: images[i - 1].1, dark: images[i].1)
                let nominal = pow(2, images[i - 1].0.ev - images[i].0.ev)
                let chosen = ratio.isFinite && ratio >= nominal * 0.5 && ratio <= nominal * 2
                    ? ratio
                    : pow(2, images[i - 1].0.exposureOffset - images[i].0.exposureOffset)
                scales[i] = scales[i - 1] * chosen
            }
        }

        let refIndex = images.firstIndex(where: { $0.0.image == reference.image }) ?? 0
        let (shot, raster) = images[refIndex]
        let merged = merge(images, scales: scales)
        let sx = Double(raster.width) / Double(shot.imageWH[0])
        let sy = Double(raster.height) / Double(shot.imageWH[1])
        let fx = shot.intrinsics[0] * sx, fy = shot.intrinsics[4] * sy
        let cx = shot.intrinsics[6] * sx, cy = shot.intrinsics[7] * sy
        let m = shot.pose
        for py in 0..<raster.height {
            for px in 0..<raster.width {
                let dx = (Double(px) + 0.5 - cx) / fx
                let dy = -(Double(py) + 0.5 - cy) / fy
                let dz = -1.0
                var wx = m[0] * dx + m[4] * dy + m[8] * dz
                var wy = m[1] * dx + m[5] * dy + m[9] * dz
                var wz = m[2] * dx + m[6] * dy + m[10] * dz
                let norm = sqrt(wx * wx + wy * wy + wz * wz)
                wx /= norm; wy /= norm; wz /= norm
                let lon = atan2(wx, -wz), lat = asin(max(-1, min(1, wy)))
                let ox = (Int((lon / (2 * .pi) + 0.5) * Double(width))) % width
                let oy = max(0, min(height - 1, Int((0.5 - lat / .pi) * Double(height))))
                let centerWeight = max(0.05, 1 - hypot(Double(px) / Double(raster.width) - 0.5,
                                                       Double(py) / Double(raster.height) - 0.5) * 1.6)
                let dst = oy * width + ox
                for c in 0..<3 { accum[dst * 3 + c] += Double(merged[(py * raster.width + px) * 3 + c]) * centerWeight }
                weights[dst] += centerWeight
            }
        }
    }

    private static func loadRaster(_ url: URL, maxWidth: Int) -> Raster? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxWidth,
                                        kCGImageSourceCreateThumbnailWithTransform: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let w = image.width, h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h)); return true
        }
        guard ok else { return nil }
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            for c in 0..<3 { rgb[i * 3 + c] = linearize[Int(rgba[i * 4 + c])] }
        }
        return Raster(width: w, height: h, rgb: rgb)
    }

    private static func measuredRatio(bright: Raster, dark: Raster) -> Double {
        let n = min(bright.width * bright.height, dark.width * dark.height)
        var ratios: [Float] = []
        ratios.reserveCapacity(n / 4)
        for i in 0..<n {
            let b = (bright.rgb[i * 3] + bright.rgb[i * 3 + 1] + bright.rgb[i * 3 + 2]) / 3
            let d = (dark.rgb[i * 3] + dark.rgb[i * 3 + 1] + dark.rgb[i * 3 + 2]) / 3
            if b > 0.05 && b < 0.6 && d > 0.01 { ratios.append(b / d) }
        }
        guard ratios.count > 200 else { return .nan }
        ratios.sort(); return Double(ratios[ratios.count / 2])
    }

    private static func merge(_ images: [(Shot, Raster)], scales: [Double]) -> [Float] {
        let count = images[0].1.width * images[0].1.height
        var out = [Float](repeating: 0, count: count * 3)
        for i in 0..<count {
            var selected = images.count - 1
            if images.count > 1 {
                for j in stride(from: images.count - 2, through: 0, by: -1) {
                    let maxC = max(images[j].1.rgb[i * 3], max(images[j].1.rgb[i * 3 + 1], images[j].1.rgb[i * 3 + 2]))
                    if maxC < 0.85 { selected = j }
                }
            } else { selected = 0 }
            for c in 0..<3 { out[i * 3 + c] = Float(Double(images[selected].1.rgb[i * 3 + c]) * scales[selected]) }
        }
        return out
    }

    private static func fillGaps(width: Int, height: Int, accum: inout [Double], weights: inout [Double], iterations: Int = 8) {
        // Propagate nearby covered pixels into holes (mainly the small nadir/zenith gaps).
        for _ in 0..<iterations {
            var next = accum, nextWeights = weights
            var filled = 0
            for y in 0..<height {
                for x in 0..<width where weights[y * width + x] == 0 {
                    var sum = [Double](repeating: 0, count: 3), n = 0.0
                    for oy in -1...1 { for ox in -1...1 where ox != 0 || oy != 0 {
                        let xx = (x + ox + width) % width, yy = y + oy
                        if yy >= 0 && yy < height {
                            let i = yy * width + xx
                            if weights[i] > 0 { for c in 0..<3 { sum[c] += accum[i * 3 + c] / weights[i] }; n += 1 }
                        }
                    } }
                    if n > 0 {
                        let i = y * width + x
                        for c in 0..<3 { next[i * 3 + c] = sum[c] / n }
                        nextWeights[i] = 1
                        filled += 1
                    }
                }
            }
            if filled == 0 { break }
            accum = next; weights = nextWeights
        }
    }

    private static func encodeRadiance(width: Int, height: Int, accum: [Double], weights: [Double]) -> Data {
        var d = Data("#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y \(height) +X \(width)\n".utf8)
        for y in 0..<height {
            var row = [UInt8](repeating: 0, count: width * 4)
            for x in 0..<width {
                let p = y * width + x, w = max(weights[p], 1e-8)
                let r = Float(accum[p * 3] / w), g = Float(accum[p * 3 + 1] / w), b = Float(accum[p * 3 + 2] / w)
                let v = max(r, max(g, b))
                if v > 1e-32 {
                    let e = Int(floor(log2(v))) + 1
                    let s = 256 / pow(2, Float(e))
                    row[x * 4] = UInt8(max(0, min(255, Int(r * s))))
                    row[x * 4 + 1] = UInt8(max(0, min(255, Int(g * s))))
                    row[x * 4 + 2] = UInt8(max(0, min(255, Int(b * s))))
                    row[x * 4 + 3] = UInt8(max(0, min(255, e + 128)))
                }
            }
            if width >= 8 && width <= 32767 {
                d.append(contentsOf: [2, 2, UInt8((width >> 8) & 255), UInt8(width & 255)])
                for c in 0..<4 {
                    var x = 0
                    while x < width {
                        var run = 1
                        while x + run < width && run < 127 && row[(x + run) * 4 + c] == row[x * 4 + c] { run += 1 }
                        if run >= 4 {
                            d.append(UInt8(128 + run)); d.append(row[x * 4 + c]); x += run
                        } else {
                            let start = x; x += run
                            while x < width && x - start < 128 {
                                var look = 1
                                while x + look < width && look < 4 && row[(x + look) * 4 + c] == row[x * 4 + c] { look += 1 }
                                // A literal packet holds at most 128 bytes (a count above 128 means "run").
                                if look >= 4 || x - start + look > 128 { break }
                                x += look
                            }
                            d.append(UInt8(x - start))
                            for i in start..<x { d.append(row[i * 4 + c]) }
                        }
                    }
                }
            } else { d.append(contentsOf: row) }
        }
        return d
    }
}
