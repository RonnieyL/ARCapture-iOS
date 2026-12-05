import RealityKit
import UIKit
import simd

enum GroundSurface: String, CaseIterable, Hashable {
    case off = "Off"
    case grass = "Grass"
    case carpet = "Carpet"
}

@MainActor
final class GroundInteraction {
    private struct Blade {
        let entity: ModelEntity
        let root: SIMD2<Float>
        let rest: simd_quatf
        let height: Float
        var bend = SIMD2<Float>.zero
        var compression: Float = 0
    }

    private struct Paw {
        let offset: SIMD2<Float>
        let liftPhase: Float
    }

    private static let radius: Float = 0.17
    private static let recoveryRate: Float = 4
    private static let contactRate: Float = 20
    private static let settleThreshold: Float = 0.002
    private static let up = SIMD3<Float>(0, 1, 0)
    // Lower-leg skin samples from CharacterWalk, in fox-local X/Z and fractions of a cycle.
    private static let paws: [Paw] = [
        Paw(offset: [0.055, 0.09], liftPhase: 0.5),
        Paw(offset: [-0.055, 0.09], liftPhase: 0),
        Paw(offset: [0.060, -0.13], liftPhase: 0.75),
        Paw(offset: [-0.060, -0.13], liftPhase: 0.25)
    ]

    private var blades: [Blade] = []
    private var carpet: Carpet?
    let root = Entity()
    private var contactPoints = [SIMD2<Float>](repeating: .zero, count: 4)
    private var contactWeights = [Float](repeating: 0, count: 4)
    private var recovering = false
    private var hadNearbyPaws = false

    init?(surface: GroundSurface) {
        switch surface {
        case .off: return nil
        case .grass: if !makeGrass() { return nil }
        case .carpet:
            guard let carpet = try? Carpet() else { return nil }
            self.carpet = carpet
            root.addChild(carpet.entity)
        }
    }

    private func makeGrass() -> Bool {
        var descriptor = MeshDescriptor(name: "Grass blade")
        descriptor.positions = MeshBuffers.Positions([
            [-0.019, 0, 0], [0.019, 0, 0],
            [-0.010, 0.069, 0.009], [0.010, 0.069, 0.009],
            [0, 0.115, 0.025]
        ])
        descriptor.primitives = .triangles([0, 1, 2, 1, 3, 2, 2, 3, 4])
        guard let mesh = try? MeshResource.generate(from: [descriptor]) else { return false }
        let materials = (0..<4).map { index in
            let tint = CGFloat(index) * 0.035
            var material = PhysicallyBasedMaterial()
            material.baseColor = .init(tint: UIColor(red: 0.17 + tint, green: 0.36 + tint, blue: 0.13 + tint * 0.55, alpha: 1))
            material.roughness = 0.9
            material.faceCulling = .none
            return material
        }
        var seed: UInt32 = 31
        func random() -> Float {
            seed = 1_664_525 &* seed &+ 1_013_904_223
            return Float(seed >> 8) / 16_777_216
        }

        blades.reserveCapacity(144)
        for row in 0..<12 {
            for column in 0..<12 {
                let x = (Float(column) - 5.5) * 0.116 + (random() - 0.5) * 0.065
                let z = (Float(row) - 5.5) * 0.116 + (random() - 0.5) * 0.065
                let rest = simd_quatf(angle: random() * 2 * .pi, axis: Self.up)
                let height = 0.72 + 0.5 * random()
                let entity = ModelEntity(mesh: mesh, materials: [materials[Int(random() * 4)]])
                entity.position = [x, 0.002, z]
                entity.orientation = rest
                entity.scale.y = height
                root.addChild(entity)
                blades.append(Blade(entity: entity, root: [x, z], rest: rest, height: height))
            }
        }
        return true
    }

    /// Returns true until the surface settles under the current paw contacts.
    func update(position: SIMD3<Float>, orientation: simd_quatf, walkTime: Double?, seconds: Float) -> Bool {
        let touchingPatch = max(abs(position.x), abs(position.z)) < 1.02
        guard touchingPatch || hadNearbyPaws || recovering else { return false }
        hadNearbyPaws = touchingPatch
        if touchingPatch {
            for (index, paw) in Self.paws.enumerated() {
                var stride: Float = 0
                var weight: Float = 1
                if let walkTime {
                    let phase = (Float(walkTime / 0.8) - paw.liftPhase) * 2 * .pi
                    let lift = max(0, cos(phase))
                    stride = 0.022 * sin(phase)
                    weight -= lift * lift
                }
                let local = SIMD3<Float>(paw.offset.x, 0, paw.offset.y + stride)
                let point = position + orientation.act(local)
                contactPoints[index] = [point.x, point.z]
                contactWeights[index] = weight
            }
        }

        if let carpet {
            recovering = carpet.update(seconds: seconds) { point in
                touchingPatch ? self.contact(at: point).strength : 0
            }
            return recovering
        }

        let recovery = 1 - exp(-Self.recoveryRate * seconds)
        let contactAlpha = 1 - exp(-Self.contactRate * seconds)
        recovering = false
        for index in blades.indices {
            var blade = blades[index]
            let (influence, away) = touchingPatch ? contact(at: blade.root) : (0, .zero)
            let targetBend = away * influence
            guard blade.compression != influence || blade.bend != targetBend else { continue }
            let alpha = influence > blade.compression ? contactAlpha : recovery
            blade.bend += (targetBend - blade.bend) * alpha
            blade.compression += (influence - blade.compression) * alpha
            if abs(influence - blade.compression) < Self.settleThreshold &&
                simd_length_squared(targetBend - blade.bend) < Self.settleThreshold * Self.settleThreshold {
                blade.bend = targetBend
                blade.compression = influence
            } else {
                recovering = true
            }
            let bendLength = simd_length(blade.bend)
            let rotation = bendLength > 0.0001
                ? simd_quatf(angle: 0.95 * bendLength, axis: SIMD3<Float>(blade.bend.y, 0, -blade.bend.x) / bendLength)
                : simd_quatf(angle: 0, axis: Self.up)
            blade.entity.orientation = rotation * blade.rest
            blade.entity.scale.y = blade.height * (1 - 0.20 * blade.compression)
            blades[index] = blade
        }
        return recovering
    }

    private func contact(at point: SIMD2<Float>) -> (strength: Float, away: SIMD2<Float>) {
        var strength: Float = 0
        var away = SIMD2<Float>.zero
        for paw in contactPoints.indices {
            let offset = point - contactPoints[paw]
            let distanceSquared = simd_length_squared(offset)
            guard distanceSquared < Self.radius * Self.radius else { continue }
            let distance = sqrt(distanceSquared)
            let falloff = 1 - distance / Self.radius
            let influence = falloff * falloff * contactWeights[paw]
            if influence > strength {
                strength = influence
                away = offset / max(distance, 0.001)
            }
        }
        return (strength, away)
    }

    @MainActor
    private final class Carpet {
        private static let side = 21
        private static let spacing: Float = 0.066
        private static let height: Float = 0.028
        private static let depth: Float = 0.024

        let entity: ModelEntity
        private let mesh: MeshResource
        private var part: MeshResource.Part
        private var contents: MeshResource.Contents
        private var positions: [SIMD3<Float>]
        private var normals: [SIMD3<Float>]
        private var elapsed: Float = 0

        init() throws {
            let side = Self.side
            var positions: [SIMD3<Float>] = []
            var triangles: [UInt32] = []
            for row in 0..<side {
                for column in 0..<side {
                    let x = Float(column - side / 2) * Self.spacing
                    let z = Float(row - side / 2) * Self.spacing
                    positions.append([x, Self.height, z])
                    if row < side - 1 && column < side - 1 {
                        let a = UInt32(row * side + column)
                        let b = a + 1
                        let c = a + UInt32(side)
                        triangles += [a, c, b, b, c, c + 1]
                    }
                }
            }
            let normals = Array(repeating: GroundInteraction.up, count: positions.count)
            var part = MeshResource.Part(id: "surface", materialIndex: 0)
            part.positions = MeshBuffers.Positions(positions)
            part.normals = MeshBuffers.Normals(normals)
            part.triangleIndices = MeshBuffers.TriangleIndices(triangles)
            var contents = MeshResource.Contents()
            contents.models = MeshModelCollection([.init(id: "carpet", parts: [part])])
            contents.instances = MeshInstanceCollection([.init(id: "patch", model: "carpet", at: nil)])
            let mesh = try MeshResource.generate(from: contents)
            var material = PhysicallyBasedMaterial()
            material.baseColor = .init(tint: UIColor(red: 0.52, green: 0.16, blue: 0.14, alpha: 1))
            material.roughness = 0.95
            entity = ModelEntity(mesh: mesh, materials: [material])
            self.mesh = mesh
            self.part = part
            self.contents = contents
            self.positions = positions
            self.normals = normals
        }

        func update(seconds: Float, influence: (SIMD2<Float>) -> Float) -> Bool {
            elapsed += seconds
            // The iOS 17 mesh replacement API uploads the entire small grid.
            guard elapsed >= 1.0 / 30 - 0.0001 else { return true }
            let recovery = 1 - exp(-GroundInteraction.recoveryRate * elapsed)
            let contact = 1 - exp(-GroundInteraction.contactRate * elapsed)
            elapsed = 0
            var pending = false
            var changed = false
            for index in positions.indices {
                let vertex = positions[index]
                let target = Self.height - Self.depth * influence([vertex.x, vertex.z])
                guard vertex.y != target else { continue }
                let alpha = target < vertex.y ? contact : recovery
                var height = vertex.y + (target - vertex.y) * alpha
                if abs(height - target) < Self.depth * GroundInteraction.settleThreshold {
                    height = target
                } else {
                    pending = true
                }
                positions[index].y = height
                changed = true
            }
            guard changed else { return pending }

            let side = Self.side
            for index in positions.indices {
                let column = index % side
                let row = index / side
                let left = positions[index - (column > 0 ? 1 : 0)]
                let right = positions[index + (column < side - 1 ? 1 : 0)]
                let near = positions[index - (row > 0 ? side : 0)]
                let far = positions[index + (row < side - 1 ? side : 0)]
                normals[index] = simd_normalize(simd_cross(far - near, right - left))
            }
            part.positions = MeshBuffers.Positions(positions)
            part.normals = MeshBuffers.Normals(normals)
            contents.models.update(.init(id: "carpet", parts: [part]))
            try? mesh.replace(with: contents)
            return pending
        }
    }
}
