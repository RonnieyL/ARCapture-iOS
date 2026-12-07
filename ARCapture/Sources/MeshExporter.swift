import Foundation
import ARKit
import simd

/// ARKit scene-reconstruction mesh -> world-space OBJ (+ per-face classification bytes).
/// Classes: 0 none, 1 wall, 2 floor, 3 ceiling, 4 table, 5 seat, 6 window, 7 door.
enum MeshExporter {
    struct Stats {
        var byClass: [Int: Float] = [:]   // m^2 per classification
        var faces = 0
        var total: Float { byClass.values.reduce(0, +) }
        func area(_ c: Int) -> Float { byClass[c] ?? 0 }
    }

    private static func vertex(_ g: ARMeshGeometry, _ i: Int) -> simd_float3 {
        let src = g.vertices
        let p = src.buffer.contents().advanced(by: src.offset + src.stride * i)
        let f = p.assumingMemoryBound(to: Float.self)
        return simd_float3(f[0], f[1], f[2])
    }

    private static func faceIndices(_ g: ARMeshGeometry, _ f: Int) -> (Int, Int, Int) {
        let el = g.faces
        let base = el.buffer.contents().advanced(by: f * el.indexCountPerPrimitive * el.bytesPerIndex)
        if el.bytesPerIndex == 4 {
            let p = base.assumingMemoryBound(to: UInt32.self)
            return (Int(p[0]), Int(p[1]), Int(p[2]))
        } else {
            let p = base.assumingMemoryBound(to: UInt16.self)
            return (Int(p[0]), Int(p[1]), Int(p[2]))
        }
    }

    private static func faceClass(_ g: ARMeshGeometry, _ f: Int) -> Int {
        guard let c = g.classification else { return 0 }
        let p = c.buffer.contents().advanced(by: c.offset + c.stride * f)
        return Int(p.assumingMemoryBound(to: UInt8.self).pointee)
    }

    private static func world(_ t: simd_float4x4, _ v: simd_float3) -> simd_float3 {
        let w = t * simd_float4(v, 1)
        return simd_float3(w.x, w.y, w.z)
    }

    /// Coverage per class, used by the scan guidance.
    static func stats(_ anchors: [ARMeshAnchor]) -> Stats {
        var s = Stats()
        for a in anchors {
            let g = a.geometry
            let n = g.faces.count
            s.faces += n
            for f in 0..<n {
                let (i0, i1, i2) = faceIndices(g, f)
                let v0 = world(a.transform, vertex(g, i0))
                let v1 = world(a.transform, vertex(g, i1))
                let v2 = world(a.transform, vertex(g, i2))
                let area = 0.5 * simd_length(simd_cross(v1 - v0, v2 - v0))
                s.byClass[faceClass(g, f), default: 0] += area
            }
        }
        return s
    }

    /// Writes mesh.obj (world space, metres, ARKit Y-up) and mesh_classes.u8 (one byte per face, OBJ face order).
    static func export(_ anchors: [ARMeshAnchor], to dir: URL) throws -> (vertices: Int, faces: Int) {
        let objURL = dir.appendingPathComponent("mesh.obj")
        FileManager.default.createFile(atPath: objURL.path, contents: nil)
        let h = try FileHandle(forWritingTo: objURL)
        defer { try? h.close() }
        var classes = Data()
        var text = "# ARCapture scan mesh. World space, metres, ARKit convention (Y up).\n"
        var vOffset = 0
        var nv = 0, nf = 0
        func flush() {
            if let d = text.data(using: .utf8) { h.write(d) }
            text = ""
        }
        for a in anchors {
            let g = a.geometry
            let count = g.vertices.count
            text += "o anchor_\(a.identifier.uuidString.prefix(8))\n"
            for i in 0..<count {
                let v = world(a.transform, vertex(g, i))
                text += String(format: "v %.5f %.5f %.5f\n", v.x, v.y, v.z)
                if text.utf8.count > 1_000_000 { flush() }
            }
            for f in 0..<g.faces.count {
                let (i0, i1, i2) = faceIndices(g, f)
                text += "f \(i0 + vOffset + 1) \(i1 + vOffset + 1) \(i2 + vOffset + 1)\n"
                classes.append(UInt8(truncatingIfNeeded: faceClass(g, f)))
                if text.utf8.count > 1_000_000 { flush() }
            }
            vOffset += count
            nv += count
            nf += g.faces.count
        }
        flush()
        try classes.write(to: dir.appendingPathComponent("mesh_classes.u8"))
        return (nv, nf)
    }

    /// World-space triangles (three vertices per face) and per-face classes, for raycasts and labels.
    static func worldTriangles(_ anchors: [ARMeshAnchor]) -> (tris: [simd_float3], classes: [UInt8]) {
        var tris: [simd_float3] = []
        var classes: [UInt8] = []
        for a in anchors {
            let g = a.geometry
            for f in 0..<g.faces.count {
                let (i0, i1, i2) = faceIndices(g, f)
                tris.append(world(a.transform, vertex(g, i0)))
                tris.append(world(a.transform, vertex(g, i1)))
                tris.append(world(a.transform, vertex(g, i2)))
                classes.append(UInt8(truncatingIfNeeded: faceClass(g, f)))
            }
        }
        return (tris, classes)
    }
}
