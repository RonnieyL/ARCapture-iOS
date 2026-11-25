import Foundation
import ARKit
import CoreImage
import ImageIO
import simd

/// Small file helpers shared by the three capture modes.
enum FrameIO {
    static let ciContext = CIContext(options: [.cacheIntermediates: false])
    static let ioQueue = DispatchQueue(label: "capture.io", qos: .utility)

    // MARK: matrices -> JSON-friendly arrays (column-major, like simd / Blender's matrix_world.transposed())

    static func array(_ m: simd_float4x4) -> [Double] {
        let c = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
        var out: [Double] = []
        for col in c { out += [Double(col.x), Double(col.y), Double(col.z), Double(col.w)] }
        return out
    }

    static func array(_ m: simd_float3x3) -> [Double] {
        let c = [m.columns.0, m.columns.1, m.columns.2]
        var out: [Double] = []
        for col in c { out += [Double(col.x), Double(col.y), Double(col.z)] }
        return out
    }

    static func array(_ v: simd_float3) -> [Double] { [Double(v.x), Double(v.y), Double(v.z)] }

    /// Common per-frame metadata: pose (camera-to-world, ARKit world: Y up, metres), intrinsics in
    /// pixels of the captured image (sensor orientation, landscape), exposure.
    static func cameraMeta(_ frame: ARFrame) -> [String: Any] {
        let cam = frame.camera
        let res = cam.imageResolution
        var d: [String: Any] = [
            "t": frame.timestamp,
            "pose_c2w": array(cam.transform),
            "intrinsics": array(cam.intrinsics),
            "image_wh": [Int(res.width), Int(res.height)],
            "exposure_duration": cam.exposureDuration,
            "exposure_offset": Double(cam.exposureOffset),
            "tracking": trackingString(cam.trackingState),
        ]
        if let ls = frame.lightEstimate {
            d["ambient_intensity"] = Double(ls.ambientIntensity)
            d["ambient_color_temperature"] = Double(ls.ambientColorTemperature)
        }
        return d
    }

    static func trackingString(_ s: ARCamera.TrackingState) -> String {
        switch s {
        case .normal: return "normal"
        case .notAvailable: return "not_available"
        case .limited(let r):
            switch r {
            case .initializing: return "limited_initializing"
            case .excessiveMotion: return "limited_excessive_motion"
            case .insufficientFeatures: return "limited_insufficient_features"
            case .relocalizing: return "limited_relocalizing"
            @unknown default: return "limited"
            }
        }
    }

    // MARK: images

    static func jpegData(_ pb: CVPixelBuffer, quality: Double = 0.92) -> Data? {
        let img = CIImage(cvPixelBuffer: pb)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let opts: [CIImageRepresentationOption: Any] = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        return ciContext.jpegRepresentation(of: img, colorSpace: cs, options: opts)
    }

    /// LiDAR depth (Float32 metres) -> little-endian UInt16 millimetres, 0 = invalid.
    static func depthMillimetres(_ pb: CVPixelBuffer) -> (Data, Int, Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return (Data(), w, h) }
        var out = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
            for x in 0..<w {
                let m = row[x]
                if m.isFinite && m > 0 { out[y * w + x] = UInt16(min(65535.0, Double(m) * 1000.0)) }
            }
        }
        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        return (data, w, h)
    }

    /// Any single-plane 8-bit buffer (depth confidence, person segmentation) -> raw bytes, row-packed.
    static func bytes8(_ pb: CVPixelBuffer) -> (Data, Int, Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return (Data(), w, h) }
        var data = Data(capacity: w * h)
        for y in 0..<h {
            data.append(base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self), count: w)
        }
        return (data, w, h)
    }

    static func writeJSON(_ obj: [String: Any], to url: URL) {
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: url)
        }
    }
}

/// Append-only writer for .jsonl metadata and raw .bin streams. Not thread-safe: use from one queue.
final class AppendFile {
    private let handle: FileHandle?
    private var buffer = Data()

    init(_ url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    func appendLine(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return }
        buffer.append(d)
        buffer.append(0x0A)
        if buffer.count > 256_000 { flush() }
    }

    func append(_ data: Data) {
        buffer.append(data)
        if buffer.count > 2_000_000 { flush() }
    }

    func flush() {
        guard !buffer.isEmpty else { return }
        handle?.write(buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func close() {
        flush()
        try? handle?.close()
    }
}
