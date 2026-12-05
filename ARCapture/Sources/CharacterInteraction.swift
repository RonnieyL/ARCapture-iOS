import ARKit
import QuartzCore
import RealityKit
import SwiftUI
import simd

@MainActor
final class CharacterInteraction: ObservableObject {
    @Published private(set) var isPlaced = false

    private var anchor: AnchorEntity?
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
        }

        origin = point
        planeID = plane.identifier
        let groundAnchor = AnchorEntity(world: point)
        groundAnchor.addChild(body)
        view.scene.addAnchor(groundAnchor)
        anchor = groundAnchor
        isPlaced = true
        show(idle)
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
        if let anchor { anchor.scene?.removeAnchor(anchor) }
        anchor = nil
        idle = nil
        walk = nil
        planeID = nil
        origin = .zero
        yaw = 0
        isPlaced = false
    }

    private func move(to position: SIMD3<Float>, in view: ARView) {
        guard simd_distance(body.position, position) > 0.01 else { return }
        destination = position
        guard motion == nil else { return }
        if let walk, animationOwner(in: walk) != nil { show(walk) }
        motion = Task { [weak self, weak view] in
            var lastTime = CACurrentMediaTime()
            while !Task.isCancelled, let view {
                let now = CACurrentMediaTime()
                let delta = Float(min(now - lastTime, 0.05))
                lastTime = now
                guard self?.step(seconds: delta, in: view) == true else { return }
                try? await Task.sleep(nanoseconds: 16_666_667)
            }
        }
    }

    private func step(seconds: Float, in view: ARView) -> Bool {
        guard view.session.currentFrame?.camera.trackingState == .normal else { return true }
        guard let destination else { return false }
        let offset = destination - body.position
        let distance = simd_length(offset)
        let travel = seconds * 0.45
        if distance <= max(travel, 0.001) {
            body.position = destination
            self.destination = nil
            motion = nil
            show(idle)
            return false
        }

        let heading = atan2(offset.x, offset.z)
        let difference = atan2(sin(heading - yaw), cos(heading - yaw))
        yaw += min(max(difference, -6 * seconds), 6 * seconds)
        body.orientation = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        body.position += offset * (travel / distance)
        return true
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
}
