import Foundation
import RealityKit
import UIKit
import simd

/// Geometry the probe renderer draws, in character space: origin at the feet, +Y up, facing +Z, metres.
struct RenderCharacter {
    /// 11 floats per vertex: position (3), normal (3), uv (2), colour (3).
    struct Mesh {
        var vertices: [Float]
        var indices: [UInt32]
    }

    struct Draw {
        var mesh: Int
        var transform: simd_float4x4 = matrix_identity_float4x4
        var baseColor: simd_float3 = simd_float3(1, 1, 1)
        var roughness: Float = 0.8
        var metallic: Float = 0
        var usesVertexColor = false
        var texture: TextureResource? = nil
    }

    var name: String
    var meshes: [Mesh] = []
    var draws: [Draw] = []
    /// Spheres that roughly fill the body (xyz centre, w radius). They stand in for it when computing how much
    /// ambient light it blocks (contact shadows, self-occlusion).
    var proxies: [simd_float4] = []
    var boundsMin = simd_float3(0, 0, 0)
    var boundsMax = simd_float3(0, 0, 0)

    var center: simd_float3 { (boundsMin + boundsMax) / 2 }
    var radius: Float { max(0.05, simd_length(boundsMax - boundsMin) / 2) }
    var height: Float { max(0.05, boundsMax.y) }

    static let vertexStride = 11

    mutating func computeBounds() {
        var lo = simd_float3(repeating: .greatestFiniteMagnitude), hi = simd_float3(repeating: -.greatestFiniteMagnitude)
        for d in draws {
            let v = meshes[d.mesh].vertices
            var i = 0
            // every 8th vertex is plenty for a bounding box
            while i + 2 < v.count {
                let p = d.transform * simd_float4(v[i], v[i + 1], v[i + 2], 1)
                lo = simd_min(lo, simd_float3(p.x, p.y, p.z)); hi = simd_max(hi, simd_float3(p.x, p.y, p.z))
                i += RenderCharacter.vertexStride * 8
            }
        }
        if lo.x <= hi.x { boundsMin = lo; boundsMax = hi }
    }
}

enum CharacterKind: String, CaseIterable, Identifiable {
    /// `fox` is the animated RealityKit character (lit by blended probe environments); the rest are drawn by ProbeRenderer.
    case tunto, balls, bear, file, fox
    var id: String { rawValue }
    var title: String {
        switch self {
        case .tunto: return "Tunto"
        case .balls: return "Chrome + matte"
        case .bear: return "Bear"
        case .file: return "USDZ"
        case .fox: return "Fox"
        }
    }
}

enum CharacterLibrary {
    /// A unit sphere (radius 1) as a mesh.
    static func sphereMesh(segments: Int = 40, rings: Int = 28) -> RenderCharacter.Mesh {
        var v: [Float] = []
        var idx: [UInt32] = []
        for r in 0...rings {
            let phi = Float(r) / Float(rings) * .pi
            for s in 0...segments {
                let theta = Float(s) / Float(segments) * 2 * .pi
                let n = simd_float3(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
                v += [n.x, n.y, n.z, n.x, n.y, n.z, Float(s) / Float(segments), Float(r) / Float(rings), 1, 1, 1]
            }
        }
        let w = UInt32(segments + 1)
        for r in 0..<UInt32(rings) {
            for s in 0..<UInt32(segments) {
                let a = r * w + s, b = a + w
                idx += [a, a + 1, b, a + 1, b + 1, b]
            }
        }
        return RenderCharacter.Mesh(vertices: v, indices: idx)
    }

    private static func placed(_ position: simd_float3, _ scale: simd_float3) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.0.x = scale.x; m.columns.1.y = scale.y; m.columns.2.z = scale.z
        m.columns.3 = simd_float4(position.x, position.y, position.z, 1)
        return m
    }

    /// A mirror ball and a matte grey ball, the standard way to check lighting: the mirror ball should show the
    /// room in the right directions, the matte ball should be shaded like nearby real objects.
    static func balls() -> RenderCharacter {
        var c = RenderCharacter(name: "Chrome + matte balls")
        c.meshes = [sphereMesh(segments: 64, rings: 48)]
        let r: Float = 0.075
        c.draws = [
            .init(mesh: 0, transform: placed(simd_float3(-0.095, r, 0), simd_float3(repeating: r)),
                  baseColor: simd_float3(0.95, 0.95, 0.95), roughness: 0.03, metallic: 1),
            .init(mesh: 0, transform: placed(simd_float3(0.095, r, 0), simd_float3(repeating: r)),
                  baseColor: simd_float3(0.5, 0.5, 0.5), roughness: 0.9, metallic: 0),
        ]
        c.proxies = [simd_float4(-0.095, r, 0, r), simd_float4(0.095, r, 0, r)]
        c.computeBounds()
        return c
    }

    /// The placeholder plush bear (about 46 cm), built from spheres.
    static func bear() -> RenderCharacter {
        var c = RenderCharacter(name: "Bear")
        c.meshes = [sphereMesh()]
        let fur = simd_float3(0.30, 0.095, 0.025), muzzle = simd_float3(0.64, 0.38, 0.17), dark = simd_float3(0.003, 0.003, 0.003)
        func add(_ radius: Float, _ p: simd_float3, _ color: simd_float3, _ scale: simd_float3 = simd_float3(1, 1, 1), rough: Float = 0.85) {
            c.draws.append(.init(mesh: 0, transform: placed(p, scale * radius), baseColor: color, roughness: rough, metallic: 0))
            let r = radius * (scale.x + scale.y + scale.z) / 3
            if r > 0.03 { c.proxies.append(simd_float4(p.x, p.y, p.z, r)) }
        }
        add(0.14, simd_float3(0, 0.17, 0), fur, simd_float3(0.88, 1.0, 0.72))
        add(0.115, simd_float3(0, 0.35, 0), fur, simd_float3(1.0, 0.94, 0.88))
        for x in [Float(-0.083), 0.083] {
            add(0.047, simd_float3(x, 0.435, 0), fur)
            add(0.014, simd_float3(x * 0.55, 0.365, 0.099), dark, rough: 0.15)
            add(0.060, simd_float3(x * 1.55, 0.19, 0), fur, simd_float3(1.0, 0.78, 0.8))
            add(0.068, simd_float3(x * 1.35, 0.055, 0.025), fur, simd_float3(1.1, 0.65, 1.0))
        }
        add(0.050, simd_float3(0, 0.322, 0.086), muzzle, simd_float3(1.0, 0.72, 0.72))
        add(0.014, simd_float3(0, 0.34, 0.124), dark, simd_float3(1.2, 0.8, 0.65), rough: 0.15)
        c.computeBounds()
        return c
    }

    /// Tunto (the CS184 creature), baked from tunto.glb into Tunto.chr by tools/export_character.py.
    /// File: "CHAR", version, part count, sphere count; spheres (4 floats each); then per part:
    /// vertex count, index count, base colour (3 floats), roughness, metallic, uses-vertex-colour flag,
    /// vertices (11 floats each), indices (UInt32).
    static func tunto() -> RenderCharacter? {
        guard let url = Bundle.main.url(forResource: "Tunto", withExtension: "chr"),
              let data = try? Data(contentsOf: url), data.count > 16 else { return nil }
        var c = RenderCharacter(name: "Tunto")
        var ok = true
        data.withUnsafeBytes { raw in
            var off = 0
            func u32() -> Int {
                guard off + 4 <= raw.count else { ok = false; return 0 }
                let v = raw.loadUnaligned(fromByteOffset: off, as: UInt32.self); off += 4
                return Int(v)
            }
            func f32() -> Float {
                guard off + 4 <= raw.count else { ok = false; return 0 }
                let v = raw.loadUnaligned(fromByteOffset: off, as: Float.self); off += 4
                return v
            }
            guard u32() == 0x5241_4843 else { ok = false; return }      // "CHAR"
            _ = u32()
            let parts = u32(), spheres = u32()
            guard parts < 64, spheres < 256 else { ok = false; return }
            for _ in 0..<spheres { c.proxies.append(simd_float4(f32(), f32(), f32(), f32())) }
            for _ in 0..<parts {
                let nv = u32(), ni = u32()
                let color = simd_float3(f32(), f32(), f32())
                let rough = f32(), metal = f32()
                let vertexColor = u32() != 0
                let vBytes = nv * RenderCharacter.vertexStride * 4, iBytes = ni * 4
                guard ok, off + vBytes + iBytes <= raw.count else { ok = false; return }
                var verts = [Float](repeating: 0, count: nv * RenderCharacter.vertexStride)
                verts.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[off..<(off + vBytes)])) }
                off += vBytes
                var idx = [UInt32](repeating: 0, count: ni)
                idx.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[off..<(off + iBytes)])) }
                off += iBytes
                c.meshes.append(.init(vertices: verts, indices: idx))
                c.draws.append(.init(mesh: c.meshes.count - 1, baseColor: color, roughness: rough, metallic: metal, usesVertexColor: vertexColor))
            }
        }
        guard ok, !c.draws.isEmpty else { return nil }
        if c.proxies.count > 24 { c.proxies = Array(c.proxies.prefix(24)) }
        c.computeBounds()
        return c
    }

    /// A USDZ model as static geometry (its rest pose; skeletal animation isn't carried over).
    static func fromEntity(_ root: Entity, name: String) -> RenderCharacter? {
        var c = RenderCharacter(name: name)
        var points: [simd_float3] = []

        func visit(_ e: Entity) {
            if let model = e.components[ModelComponent.self] {
                let toRoot = e.transformMatrix(relativeTo: root)
                let contents = model.mesh.contents
                var byID: [String: MeshResource.Model] = [:]
                for m in contents.models { byID[m.id] = m }
                var instances: [(MeshResource.Model, simd_float4x4)] = []
                for i in contents.instances { if let m = byID[i.model] { instances.append((m, i.transform)) } }
                if instances.isEmpty { for m in contents.models { instances.append((m, matrix_identity_float4x4)) } }
                for (m, t) in instances {
                    for part in m.parts {
                        let pos = part.positions.elements
                        guard let tri = part.triangleIndices?.elements, !pos.isEmpty, !tri.isEmpty else { continue }
                        var nrm = part.normals?.elements ?? []
                        if nrm.count != pos.count {
                            nrm = [simd_float3](repeating: simd_float3(0, 0, 0), count: pos.count)
                            var k = 0
                            while k + 2 < tri.count {
                                let a = Int(tri[k]), b = Int(tri[k + 1]), d = Int(tri[k + 2])
                                let g = simd_cross(pos[b] - pos[a], pos[d] - pos[a])
                                nrm[a] += g; nrm[b] += g; nrm[d] += g
                                k += 3
                            }
                            nrm = nrm.map { simd_length($0) > 0 ? simd_normalize($0) : simd_float3(0, 1, 0) }
                        }
                        let uvs = part.textureCoordinates?.elements ?? []
                        var verts = [Float]()
                        verts.reserveCapacity(pos.count * RenderCharacter.vertexStride)
                        for i in 0..<pos.count {
                            let uv = i < uvs.count ? uvs[i] : simd_float2(0, 0)
                            verts += [pos[i].x, pos[i].y, pos[i].z, nrm[i].x, nrm[i].y, nrm[i].z, uv.x, 1 - uv.y, 1, 1, 1]
                        }
                        var draw = RenderCharacter.Draw(mesh: c.meshes.count, transform: toRoot * t)
                        let mi = part.materialIndex
                        if mi >= 0 && mi < model.materials.count {
                            if let pbr = model.materials[mi] as? PhysicallyBasedMaterial {
                                draw.baseColor = linearRGB(pbr.baseColor.tint)
                                draw.roughness = pbr.roughness.scale
                                draw.metallic = pbr.metallic.scale
                                draw.texture = pbr.baseColor.texture?.resource
                            } else if let simple = model.materials[mi] as? SimpleMaterial {
                                draw.baseColor = linearRGB(simple.color.tint)
                                draw.texture = simple.color.texture?.resource
                            }
                        }
                        c.meshes.append(.init(vertices: verts, indices: tri))
                        c.draws.append(draw)
                        var i = 0
                        let step = max(1, pos.count / 400)
                        while i < pos.count {
                            let p = (toRoot * t) * simd_float4(pos[i], 1)
                            points.append(simd_float3(p.x, p.y, p.z))
                            i += step
                        }
                    }
                }
            }
            for child in e.children { visit(child) }
        }
        visit(root)
        guard !c.draws.isEmpty else { return nil }
        c.computeBounds()
        // Stand it on the floor, centred.
        let shift = simd_float3(-(c.boundsMin.x + c.boundsMax.x) / 2, -c.boundsMin.y, -(c.boundsMin.z + c.boundsMax.z) / 2)
        var move = matrix_identity_float4x4
        move.columns.3 = simd_float4(shift.x, shift.y, shift.z, 1)
        for i in c.draws.indices { c.draws[i].transform = move * c.draws[i].transform }
        c.proxies = fitSpheres(points.map { $0 + shift }, count: 14)
        c.computeBounds()
        return c
    }

    private static func linearRGB(_ color: UIColor) -> simd_float3 {
        var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        func lin(_ v: CGFloat) -> Float { pow(Float(max(0, min(1, v))), 2.2) }
        return simd_float3(lin(r), lin(g), lin(b))
    }

    /// Rough sphere proxies for any mesh: k-means clusters of surface points, each replaced by a sphere pulled
    /// toward the mesh centre so that it sits inside the body rather than on its surface.
    static func fitSpheres(_ pts: [simd_float3], count: Int) -> [simd_float4] {
        guard pts.count >= count, count > 0 else { return [] }
        var centers = (0..<count).map { pts[$0 * pts.count / count] }
        var assign = [Int](repeating: 0, count: pts.count)
        for _ in 0..<8 {
            for (i, p) in pts.enumerated() {
                var best = 0
                var bd = Float.greatestFiniteMagnitude
                for (k, c) in centers.enumerated() {
                    let d = simd_length_squared(p - c)
                    if d < bd { bd = d; best = k }
                }
                assign[i] = best
            }
            var sum = [simd_float3](repeating: simd_float3(0, 0, 0), count: count)
            var n = [Float](repeating: 0, count: count)
            for (i, p) in pts.enumerated() { sum[assign[i]] += p; n[assign[i]] += 1 }
            for k in 0..<count where n[k] > 0 { centers[k] = sum[k] / n[k] }
        }
        var out: [simd_float4] = []
        for k in 0..<count {
            var r2: Float = 0
            var n: Float = 0
            for (i, p) in pts.enumerated() where assign[i] == k { r2 += simd_length_squared(p - centers[k]); n += 1 }
            guard n > 0 else { continue }
            let r = max(0.01, sqrt(r2 / n) * 0.8)
            out.append(simd_float4(centers[k].x, centers[k].y, centers[k].z, r))
        }
        return out
    }
}
