import Foundation
import ARKit
import simd

/// The room as triangles in ARKit world space, with ARKit's per-face class:
/// 0 none, 1 wall, 2 floor, 3 ceiling, 4 table, 5 seat, 6 window, 7 door.
/// Built from a saved scan (mesh.obj + mesh_classes.u8) or from the live reconstruction.
final class SceneModel {
    static let classNames = ["object", "wall", "floor", "ceiling", "table", "seat", "window", "door"]

    /// Three vertices per face.
    let tris: [simd_float3]
    let classes: [UInt8]
    var faceCount: Int { classes.count }

    init(tris: [simd_float3], classes: [UInt8]) {
        let n = tris.count / 3
        self.tris = tris
        self.classes = classes.count == n ? classes : Array(classes.prefix(n)) + [UInt8](repeating: 0, count: max(0, n - classes.count))
    }

    static func live(_ anchors: [ARMeshAnchor]) -> SceneModel {
        let t = MeshExporter.worldTriangles(anchors)
        return SceneModel(tris: t.tris, classes: t.classes)
    }

    /// Loads a scan's mesh.obj (world space) and mesh_classes.u8.
    static func load(scanDir: URL) -> SceneModel? {
        guard var data = try? Data(contentsOf: scanDir.appendingPathComponent("mesh.obj")) else { return nil }
        data.append(0)
        var verts: [simd_float3] = []
        var tris: [simd_float3] = []
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return }
            let n = raw.count - 1
            var i = 0
            while i < n {
                if base[i] == 118, i + 1 < n, base[i + 1] == 32 {          // "v "
                    var end: UnsafeMutablePointer<CChar>? = nil
                    let x = strtof(base + i + 2, &end)
                    guard let e1 = end else { break }
                    let y = strtof(UnsafePointer(e1), &end)
                    guard let e2 = end else { break }
                    let z = strtof(UnsafePointer(e2), &end)
                    verts.append(simd_float3(x, y, z))
                } else if base[i] == 102, i + 1 < n, base[i + 1] == 32 {   // "f a b c"
                    var end: UnsafeMutablePointer<CChar>? = nil
                    let a = strtol(base + i + 2, &end, 10)
                    guard let e1 = end else { break }
                    let b = strtol(UnsafePointer(e1), &end, 10)
                    guard let e2 = end else { break }
                    let c = strtol(UnsafePointer(e2), &end, 10)
                    if a >= 1, b >= 1, c >= 1, a <= verts.count, b <= verts.count, c <= verts.count {
                        tris.append(verts[a - 1]); tris.append(verts[b - 1]); tris.append(verts[c - 1])
                    } else {
                        // keep face order aligned with mesh_classes.u8
                        tris.append(.zero); tris.append(.zero); tris.append(.zero)
                    }
                }
                while i < n && base[i] != 10 { i += 1 }
                i += 1
            }
        }
        guard !tris.isEmpty else { return nil }
        let cls = (try? Data(contentsOf: scanDir.appendingPathComponent("mesh_classes.u8"))).map { [UInt8]($0) } ?? []
        return SceneModel(tris: tris, classes: cls)
    }

    /// Nearest two-sided hit (Moller-Trumbore), brute force; a few rays over a room mesh is cheap.
    func raycast(origin o: simd_float3, direction d: simd_float3, maxDistance: Float) -> (t: Float, face: Int)? {
        var best: (Float, Int)? = nil
        var tMax = maxDistance
        for f in 0..<faceCount {
            let v0 = tris[f * 3], v1 = tris[f * 3 + 1], v2 = tris[f * 3 + 2]
            let e1 = v1 - v0, e2 = v2 - v0
            let p = simd_cross(d, e2)
            let det = simd_dot(e1, p)
            if abs(det) < 1e-9 { continue }
            let inv = 1 / det
            let s = o - v0
            let u = simd_dot(s, p) * inv
            if u < 0 || u > 1 { continue }
            let q = simd_cross(s, e1)
            let v = simd_dot(d, q) * inv
            if v < 0 || u + v > 1 { continue }
            let t = simd_dot(e2, q) * inv
            if t > 0.05 && t < tMax { tMax = t; best = (t, f) }
        }
        return best.map { (t: $0.0, face: $0.1) }
    }

    /// One label per connected patch of a furniture/opening class (table, seat, window, door), at its
    /// area-weighted centre, for patches of at least `minArea` m^2.
    func labels(minArea: Float = 0.25) -> [WorldLabel] {
        struct Key: Hashable { var c: UInt8; var x: Int32; var y: Int32; var z: Int32 }
        let cell: Float = 0.5
        var area: [Key: Float] = [:]
        var centre: [Key: simd_float3] = [:]
        for f in 0..<faceCount {
            let c = classes[f]
            guard c >= 4 && c <= 7 else { continue }
            let v0 = tris[f * 3], v1 = tris[f * 3 + 1], v2 = tris[f * 3 + 2]
            let a = 0.5 * simd_length(simd_cross(v1 - v0, v2 - v0))
            guard a > 0 else { continue }
            let m = (v0 + v1 + v2) / 3
            let k = Key(c: c, x: Int32(floor(m.x / cell)), y: Int32(floor(m.y / cell)), z: Int32(floor(m.z / cell)))
            area[k, default: 0] += a
            centre[k, default: .zero] += m * a
        }
        var seen = Set<Key>()
        var out: [WorldLabel] = []
        for start in area.keys where !seen.contains(start) {
            var stack = [start]
            seen.insert(start)
            var a: Float = 0
            var m = simd_float3.zero
            while let k = stack.popLast() {
                a += area[k] ?? 0
                m += centre[k] ?? .zero
                for dx in Int32(-1)...1 { for dy in Int32(-1)...1 { for dz in Int32(-1)...1 {
                    let n = Key(c: k.c, x: k.x + dx, y: k.y + dy, z: k.z + dz)
                    if area[n] != nil && !seen.contains(n) { seen.insert(n); stack.append(n) }
                } } }
            }
            if a >= minArea { out.append(WorldLabel(text: Self.classNames[Int(start.c)], position: m / a)) }
        }
        return out
    }
}
