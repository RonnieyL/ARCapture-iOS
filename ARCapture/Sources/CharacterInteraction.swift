import ARKit
import QuartzCore
import RealityKit
import SwiftUI
import simd
import UIKit

@MainActor
final class CharacterInteraction: ObservableObject {
    @Published private(set) var isPlaced = false
    @Published var surface: GroundSurface = .off
    @Published private(set) var surfaceDetection: SurfaceDetection?

    private var anchor: AnchorEntity?
    private var floorShadow: ModelEntity?
    private var ground: GroundInteraction?
    private var groundMaterial: SurfaceMaterial?
    private var classificationRevision = 0
    private var classifying = false
    private var classificationPending = false
    private let body = Entity()
    private var idle: Entity?
    private var walk: Entity?
    private var playback: AnimationPlaybackController?
    private var motion: Task<Void, Never>?
    private var destination: SIMD3<Float>?
    private var planeID: UUID?
    private var origin = SIMD3<Float>.zero
    private var yaw: Float = 0

    func tap(_ point: CGPoint, in view: ARView) -> String? {
        guard view.session.currentFrame?.camera.trackingState == .normal else {
            return "Wait for tracking, then try again"
        }
        guard let hit = view.raycast(from: point, allowing: .existingPlaneGeometry, alignment: .horizontal).first,
              let plane = hit.anchor as? ARPlaneAnchor else {
            return "Aim at a detected area of ground"
        }
        switch plane.classification {
        case .table, .seat, .ceiling: return "Choose a spot on the ground"
        default: break
        }
        let translation = hit.worldTransform.columns.3
        let point = SIMD3<Float>(translation.x, translation.y, translation.z)
        if isPlaced {
            guard plane.identifier == planeID else { return "Tap the same ground surface" }
            move(to: SIMD3<Float>(point.x - origin.x, 0, point.z - origin.z), in: view)
            return nil
        }

        if idle == nil {
            do {
                idle = try Entity.load(named: "CharacterIdle")
                walk = try? Entity.load(named: "CharacterWalk")
            } catch {
                return "Fox asset unavailable"
            }
            if let idle {
                FoxMaterialSupport.makeMetallic(idle)
                FoxShadowSupport.install(on: idle)
            }
            if let walk {
                FoxMaterialSupport.makeMetallic(walk)
                FoxShadowSupport.install(on: walk)
            }
        }

        origin = point
        planeID = plane.identifier
        let groundAnchor = AnchorEntity(world: point)
        if #unavailable(iOS 18.0) {
            let shadow = Self.makeFloorShadow()
            groundAnchor.addChild(shadow)
            floorShadow = shadow
        }
        groundAnchor.addChild(body)
        view.scene.addAnchor(groundAnchor)
        anchor = groundAnchor
        isPlaced = true
        show(idle)
        refreshSurface(in: view)
        return nil
    }

    func clear() {
        motion?.cancel()
        motion = nil
        destination = nil
        playback?.stop()
        playback = nil
        body.children.removeAll()
        body.removeFromParent()
        body.transform = Transform()
        floorShadow?.removeFromParent()
        floorShadow = nil
        if let anchor { anchor.scene?.removeAnchor(anchor) }
        anchor = nil
        ground = nil
        groundMaterial = nil
        invalidateClassification()
        surface = .off
        idle = nil
        walk = nil
        planeID = nil
        origin = .zero
        yaw = 0
        isPlaced = false
    }

    private func move(to position: SIMD3<Float>, in view: ARView) {
        guard simd_distance(body.position, position) > 0.01 else { return }
        if surface == .auto { invalidateClassification() }
        if destination == nil, let walk, animationOwner(in: walk) != nil { show(walk) }
        destination = position
        startUpdates(in: view)
    }

    func refreshSurface(in view: ARView) {
        invalidateClassification()
        switch surface {
        case .off: setGround(.unknown, center: .zero, in: view)
        case .grass: setGround(.grass, center: .zero, in: view)
        case .carpet: setGround(.carpet, center: .zero, in: view)
        case .auto:
            setGround(.unknown, center: .zero, in: view)
            classifyGround(in: view)
        }
    }

    private func setGround(_ material: SurfaceMaterial, center: SIMD3<Float>, in view: ARView) {
        if let ground, groundMaterial == material, simd_distance(ground.root.position, center) <= 0.60 { return }
        ground?.root.removeFromParent()
        ground = nil
        groundMaterial = nil
        guard let anchor, material == .grass || material == .carpet,
              let patch = GroundInteraction(material: material) else { return }
        patch.root.position = center
        anchor.addChild(patch.root)
        ground = patch
        groundMaterial = material
        startUpdates(in: view)
    }

    private func invalidateClassification() {
        classificationRevision &+= 1
        classificationPending = false
        surfaceDetection = nil
    }

    private func classifyGround(in view: ARView) {
        guard surface == .auto, isPlaced, destination == nil else { return }
        if classifying {
            classificationPending = true
            return
        }
        classificationPending = false
        let center = body.position
        let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
        guard let frame = view.session.currentFrame, frame.camera.trackingState == .normal,
              let image = SurfaceClassifier.crop(
                  frame: frame, point: origin + center,
                  orientation: orientation == .unknown ? .portrait : orientation,
                  viewport: view.bounds.size
              ) else {
            surfaceDetection = .unknown
            setGround(.unknown, center: center, in: view)
            return
        }
        classifying = true
        let revision = classificationRevision
        Task { [weak self, weak view] in
            let detection = await SurfaceClassifier.classify(image)
            guard let self else { return }
            self.classifying = false
            guard let view else { return }
            if revision == self.classificationRevision, self.surface == .auto, self.isPlaced, self.destination == nil {
                let current = view.session.currentFrame?.camera.trackingState == .normal ? detection : .unknown
                self.surfaceDetection = current
                self.setGround(current.material, center: center, in: view)
            }
            if self.classificationPending { self.classifyGround(in: view) }
        }
    }

    private func startUpdates(in view: ARView) {
        guard motion == nil else { return }
        motion = Task { [weak self, weak view] in
            var lastTime = CACurrentMediaTime()
            while !Task.isCancelled, let view {
                let now = CACurrentMediaTime()
                let delta = Float(now - lastTime)
                lastTime = now
                guard self?.update(seconds: delta, in: view) == true else { return }
                try? await Task.sleep(nanoseconds: 16_666_667)
            }
        }
    }

    private func update(seconds: Float, in view: ARView) -> Bool {
        let tracking = view.session.currentFrame?.camera.trackingState == .normal
        if tracking, let destination {
            step(toward: destination, seconds: min(seconds, 0.05))
            if self.destination == nil, surface == .auto { classifyGround(in: view) }
        }
        floorShadow?.position = SIMD3<Float>(body.position.x, 0.004, body.position.z)
        let walking = tracking && destination != nil && walk?.parent === body
        let recovering = ground.map {
            $0.update(
                position: body.position - $0.root.position,
                orientation: body.orientation,
                walkTime: walking ? playback?.time : nil,
                seconds: seconds
            )
        } ?? false
        if destination != nil || recovering { return true }
        motion = nil
        return false
    }

    private func step(toward destination: SIMD3<Float>, seconds: Float) {
        let offset = destination - body.position
        let distance = simd_length(offset)
        if distance > 0.001 {
            let heading = atan2(offset.x, offset.z)
            let difference = atan2(sin(heading - yaw), cos(heading - yaw))
            let turn = min(max(difference, -6 * seconds), 6 * seconds)
            yaw += turn
            body.orientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
            // Finish most of the turn before taking a short step or reversing.
            guard abs(difference - turn) <= 0.25 else { return }
        }
        let travel = seconds * 0.45
        if distance <= max(travel, 0.001) {
            body.position = destination
            self.destination = nil
            show(idle)
            return
        }

        body.position += offset * (travel / distance)
    }

    private func show(_ model: Entity?) {
        guard let model, model.parent !== body else { return }
        playback?.stop()
        playback = nil
        body.children.removeAll()
        body.addChild(model)
        if let owner = animationOwner(in: model), let clip = owner.availableAnimations.first {
            playback = owner.playAnimation(clip.repeat(duration: .infinity))
        }
    }

    private func animationOwner(in entity: Entity) -> Entity? {
        if !entity.availableAnimations.isEmpty { return entity }
        return entity.children.lazy.compactMap { self.animationOwner(in: $0) }.first
    }

    /// Soft contact shadow decal on the detected floor. This grounds the fox visually; it is not yet a
    /// light-direction shadow and does not model window or lamp occlusion.
    static func makeFloorShadow() -> ModelEntity {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var material = UnlitMaterial(color: UIColor.black.withAlphaComponent(0.20))
        if let gradient = CGGradient(
               colorsSpace: colorSpace,
               colors: [UIColor.black.withAlphaComponent(0.32).cgColor, UIColor.clear.cgColor] as CFArray,
               locations: [0, 1]
           ),
           let context = CGContext(
               data: nil,
               width: 128,
               height: 128,
               bitsPerComponent: 8,
               bytesPerRow: 0,
               space: colorSpace,
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           ) {
            let center = CGPoint(x: 64, y: 64)
            context.drawRadialGradient(
                gradient,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: 64,
                options: []
            )
            if let image = context.makeImage(),
               let texture = try? TextureResource.generate(
                   from: image,
                   withName: "FoxFloorShadow",
                   options: .init(semantic: .color)
               ) {
                material.color = .init(tint: .white, texture: .init(texture))
                material.blending = .transparent(opacity: 1.0)
            }
        }
        let entity = ModelEntity(mesh: .generatePlane(width: 0.58, depth: 0.42), materials: [material])
        entity.position.y = 0.004
        return entity
    }
}

/// Installs RealityKit's AR grounding shadow on every mesh in the Fox hierarchy.
/// RealityKit's component is iOS 18+ and is intentionally separate from physical-light shadows.
@MainActor
enum FoxShadowSupport {
    @discardableResult
    static func install(on root: Entity) -> Bool {
        guard #available(iOS 18.0, *) else { return false }
        applyGroundingShadow(to: root)
        return true
    }

    @available(iOS 18.0, *)
    private static func applyGroundingShadow(to entity: Entity) {
        if entity.components[ModelComponent.self] != nil {
            entity.components.set(GroundingShadowComponent(castsShadow: true))
        }
        for child in entity.children {
            applyGroundingShadow(to: child)
        }
    }
}

/// Preserves the Fox's authored colors and textures while making every PBR mesh metallic and polished.
@MainActor
enum FoxMaterialSupport {
    static func makeMetallic(_ root: Entity) {
        if var model = root.components[ModelComponent.self] {
            model.materials = model.materials.map { material in
                guard var pbr = material as? PhysicallyBasedMaterial else { return material }
                pbr.metallic = .init(floatLiteral: 1.0)
                pbr.roughness = .init(floatLiteral: 0.08)
                return pbr
            }
            root.components.set(model)
        }
        for child in root.children {
            makeMetallic(child)
        }
    }

    @available(iOS 18.0, *)
    static func receiveImageBasedLight(on root: Entity, from light: Entity) {
        if root.components[ModelComponent.self] != nil {
            root.components.set(ImageBasedLightReceiverComponent(imageBasedLight: light))
        }
        for child in root.children {
            receiveImageBasedLight(on: child, from: light)
        }
    }
}
