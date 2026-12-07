import ARKit
import CoreImage
import Foundation
import ImageIO
import UIKit
import Vision
import simd

enum SurfaceMaterial: String, Hashable, Sendable {
    case grass = "Grass"
    case carpet = "Carpet"
    case wood = "Wood"
    case concrete = "Concrete"
    case tile = "Tile"
    case unknown = "Unknown"

    var roughness: Float? {
        switch self {
        case .grass: return 0.90
        case .carpet: return 0.95
        case .wood: return 0.45
        case .concrete: return 0.85
        case .tile: return 0.15
        case .unknown: return nil
        }
    }

    var metallic: Float { 0 }
}

struct SurfaceDetection: Sendable {
    let material: SurfaceMaterial
    let confidence: Float?

    static let unknown = Self(material: .unknown, confidence: nil)
}

enum SurfaceClassifier {
    private static let queue = DispatchQueue(label: "interaction.surface-classification", qos: .userInitiated)
    private static let labels: [String: SurfaceMaterial] = [
        "grass": .grass, "lawn": .grass, "turf": .grass,
        "carpet": .carpet, "rug": .carpet, "carpeting": .carpet,
        "wood": .wood, "hardwood": .wood, "wood floor": .wood, "wood flooring": .wood, "parquet": .wood,
        "concrete": .concrete, "concrete floor": .concrete,
        "tile": .tile, "floor tile": .tile, "tile floor": .tile, "ceramic tile": .tile
    ]

    private static func normalizedLabel(_ identifier: String) -> String {
        identifier.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "_" || $0 == "-" })
            .joined(separator: " ")
    }

    static func classify(_ image: CIImage, confidenceThreshold: Float = 0.50) async -> SurfaceDetection {
        await withCheckedContinuation { continuation in
            queue.async {
                let result: SurfaceDetection = autoreleasepool {
                    let request = VNClassifyImageRequest()
                    let handler = VNImageRequestHandler(ciImage: image, options: [:])
                    do {
                        let supported = Set(try request.supportedIdentifiers())
                        guard supported.contains(where: { labels[normalizedLabel($0)] != nil }) else { return .unknown }
                        try handler.perform([request])
                        let observations = (request.results ?? []).map { ($0.identifier, $0.confidence) }
                        return interpret(observations, supported: supported, confidenceThreshold: confidenceThreshold)
                    } catch {
                        return .unknown
                    }
                }
                continuation.resume(returning: result)
            }
        }
    }

    static func interpret(
        _ observations: [(String, Float)],
        supported: Set<String>,
        confidenceThreshold: Float,
        ambiguityMargin: Float = 0.10
    ) -> SurfaceDetection {
        var scores: [SurfaceMaterial: Float] = [:]
        for (identifier, confidence) in observations where supported.contains(identifier) {
            guard confidence.isFinite, (0...1).contains(confidence) else { continue }
            let material = labels[normalizedLabel(identifier)] ?? .unknown
            scores[material] = max(scores[material] ?? 0, confidence)
        }
        guard let best = scores.filter({ $0.key != .unknown }).max(by: { $0.value < $1.value }),
              best.value >= confidenceThreshold else { return .unknown }
        let alternative = scores.filter { $0.key != best.key }.values.max() ?? 0
        guard best.value - alternative >= ambiguityMargin else { return .unknown }
        return SurfaceDetection(material: best.key, confidence: best.value)
    }

    static func crop(frame: ARFrame, point: SIMD3<Float>, orientation: UIInterfaceOrientation, viewport: CGSize) -> CIImage? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        let camera = frame.camera
        let display = frame.displayTransform(for: orientation, viewportSize: viewport)
        let viewToImage = display.inverted()
        let raw = CIImage(cvPixelBuffer: frame.capturedImage)
        let extent = raw.extent
        let worldToCamera = camera.transform.inverse
        let halfSize: Float = 0.16
        var minimum = CGPoint(x: CGFloat.infinity, y: CGFloat.infinity)
        var maximum = CGPoint(x: -CGFloat.infinity, y: -CGFloat.infinity)
        for x in [-halfSize, halfSize] {
            for z in [-halfSize, halfSize] {
                let corner = point + SIMD3<Float>(x, 0, z)
                guard (worldToCamera * SIMD4<Float>(corner, 1)).z < -0.05 else { return nil }
                let screen = camera.projectPoint(corner, orientation: orientation, viewportSize: viewport)
                let normalized = CGPoint(x: screen.x / viewport.width, y: screen.y / viewport.height)
                guard normalized.x.isFinite, normalized.y.isFinite else { return nil }
                let pixel = normalized.applying(viewToImage)
                let sample = CGPoint(x: extent.minX + pixel.x * extent.width, y: extent.minY + (1 - pixel.y) * extent.height)
                minimum = CGPoint(x: min(minimum.x, sample.x), y: min(minimum.y, sample.y))
                maximum = CGPoint(x: max(maximum.x, sample.x), y: max(maximum.y, sample.y))
            }
        }
        let center = camera.projectPoint(point, orientation: orientation, viewportSize: viewport)
        guard CGRect(origin: .zero, size: viewport).contains(center) else { return nil }
        let bounds = CGRect(x: minimum.x, y: minimum.y, width: maximum.x - minimum.x, height: maximum.y - minimum.y)
        let clipped = bounds.integral.intersection(extent)
        guard !clipped.isNull, clipped.width >= 48, clipped.height >= 48,
              clipped.width * clipped.height >= 0.65 * bounds.width * bounds.height else { return nil }
        let rotation: CGImagePropertyOrientation
        if abs(display.a) >= abs(display.b) {
            rotation = display.a >= 0 ? .up : .down
        } else {
            rotation = display.b >= 0 ? .right : .left
        }
        let crop = raw.cropped(to: clipped).oriented(rotation)
        return crop.transformed(by: CGAffineTransform(translationX: -crop.extent.minX, y: -crop.extent.minY))
    }
}
