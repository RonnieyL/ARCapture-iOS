import Foundation
import ARKit
import CoreVideo
import Metal
import RealityKit
import UIKit
import simd

/// Draws the character over the camera frame, lit by a light probe, inside ARView's post-process step
/// (shaders: ProbeRenderer.metal). RealityKit only supplies the camera image and the depth of real-world
/// occluders; all lighting, shadows and the floor reflection are computed here in probe units.
///
/// Occlusion and soft shadows are ray traced (Metal ray tracing against the character's triangles) and baked
/// whenever the character, its placement or the lights change: per vertex for the character itself, per texel
/// for the floor around it. Until a bake is ready, or on devices without ray tracing, shadow maps and a
/// sphere model of the body are used instead.
final class ProbeRenderer {
    struct Settings {
        /// Live camera exposure / probe exposure (x user trim): converts probe units to this frame's pixel values.
        var exposureScale: Float = 1
        var shadowStrength: Float = 1
        var contactStrength: Float = 1
        var reflection: Float = 1
        var floorRoughness: Float = 0.5
        /// Sensor-like noise added to the character (0 = none).
        var grain: Float = 0.03
        /// Camera black level (camera-linear), added to the character so its darkest parts match the footage.
        var blackLevel: Float = 0
        /// Colour saturation applied to the character, to match the camera's rendering.
        var saturation: Float = 1
        /// 0 normal, 1 white clay (lighting only), 2 shadow ratio, 3 LiDAR depth over the camera.
        var debugView: Float = 0
        /// Real things the LiDAR sees in front of the character hide it.
        var realOcclusion = true
    }

    // MARK: state shared with the render callback (guarded by `lock`)

    private final class GPUCharacter {
        var name = ""
        var vertexBuffers: [MTLBuffer] = []
        var indexBuffers: [MTLBuffer] = []
        var indexCounts: [Int] = []
        var draws: [RenderCharacter.Draw] = []
        var textures: [MTLTexture?] = []
        var proxies: [simd_float4] = []
        var center = simd_float3(0, 0, 0)
        var radius: Float = 0.3
        var height: Float = 0.4
        /// First vertex of each draw in the bake stream (one entry per vertex of every draw, in draw order).
        var bakeOffsets: [Int] = []
        var totalVertices = 0
        /// All-zero bake stream, bound while no ray-traced bake is ready.
        var neutralBake: MTLBuffer?
        /// Ray tracing: every draw's vertices in character space (position + normal, 2 x float4 each) and the
        /// acceleration structure over their triangles.
        var bakeInput: MTLBuffer?
        var accel: MTLAccelerationStructure?
    }

    private final class GPULighting {
        var env: MTLTexture
        var mipCount: Int
        var width: Int
        var sh: [simd_float3]
        var lights: [KeyLight]
        /// Fill radiance samples: direction (world) and radiance x solid angle, 6 floats each.
        var fill: [Float]
        init(env: MTLTexture, mipCount: Int, width: Int, sh: [simd_float3], lights: [KeyLight], fill: [Float]) {
            self.env = env; self.mipCount = mipCount; self.width = width; self.sh = sh; self.lights = lights; self.fill = fill
        }
    }

    private final class Bake {
        var generation = 0
        var floor: MTLTexture
        var vertices: MTLBuffer
        var shChar: [simd_float3]
        var halfSize: Float
        init(generation: Int, floor: MTLTexture, vertices: MTLBuffer, shChar: [simd_float3], halfSize: Float) {
            self.generation = generation; self.floor = floor; self.vertices = vertices; self.shChar = shChar; self.halfSize = halfSize
        }
    }

    private let lock = NSLock()
    private var device: MTLDevice?
    private var character: GPUCharacter?
    private var lighting: GPULighting?
    private var neutral: GPULighting?
    private var placement: simd_float4x4?
    private var drawUniforms: MTLBuffer?
    private var settings = Settings()
    private var status = "renderer not started"
    private var bake: Bake?
    private var generation = 0
    private var bakeNote = ""
    private weak var arView: ARView?

    // MARK: bake-queue-only state

    private let bakeQueue = DispatchQueue(label: "capture.bake", qos: .userInitiated)
    private var bakeCommands: MTLCommandQueue?
    private var bakeFloorPipeline: MTLComputePipelineState?
    private var bakeVertexPipeline: MTLComputePipelineState?

    // MARK: render-callback-only state

    private var pipelineFormat: MTLPixelFormat = .invalid
    private var shadowPipeline: MTLRenderPipelineState?
    private var mirrorPipeline: MTLRenderPipelineState?
    private var mainPipeline: MTLRenderPipelineState?
    private var screenPipeline: MTLRenderPipelineState?
    private var depthGreater: MTLDepthStencilState?
    private var depthLess: MTLDepthStencilState?
    private var shadowMaps: MTLTexture?
    private var shadowDepth: MTLTexture?
    private var characterMSAA: MTLTexture?
    private var characterDepth: MTLTexture?
    private var characterColor: MTLTexture?
    private var mirrorColor: MTLTexture?
    private var mirrorDepth: MTLTexture?
    private var whiteTexture: MTLTexture?
    private var emptyBake: MTLTexture?
    private var pipelineError: String?
    private var frameCounter: Float = 0
    /// ARKit's LiDAR depth for the current camera frame (metres along the view axis) and its confidence (0, 1, 2).
    private var arDepthTexture: MTLTexture?
    private var arConfidenceTexture: MTLTexture?
    private var arDepthTimestamp: TimeInterval = -1

    private static let shadowSize = 1024
    private static let maxLights = 4
    private static let maxSpheres = 24
    private static let floorBakeSize = 192
    private static let sampleCount = 4

    // MARK: main-thread API

    func install(on view: ARView) {
        arView = view
        lock.lock(); device = MTLCreateSystemDefaultDevice(); lock.unlock()
        view.renderCallbacks.prepareWithDevice = { [weak self] device in
            guard let self else { return }
            self.lock.lock(); self.device = device; self.lock.unlock()
        }
        view.renderCallbacks.postProcess = { [weak self] ctx in
            guard let self else { ProbeRenderer.blit(ctx); return }
            // Metal objects made per frame are autoreleased; drain them here rather than trusting the caller's pool.
            autoreleasepool { self.render(ctx) }
        }
    }

    /// One line for the readout: what the renderer is doing, or why it isn't.
    var statusText: String {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    func update(_ change: (inout Settings) -> Void) {
        lock.lock(); change(&settings); lock.unlock()
    }

    func setCharacter(_ c: RenderCharacter?) {
        guard let c else {
            lock.lock(); character = nil; drawUniforms = nil; generation += 1; lock.unlock()
            return
        }
        lock.lock(); let dev = device; lock.unlock()
        guard let dev else { return }
        let g = GPUCharacter()
        g.name = c.name
        for m in c.meshes {
            guard !m.vertices.isEmpty, !m.indices.isEmpty,
                  let vb = dev.makeBuffer(bytes: m.vertices, length: m.vertices.count * 4, options: .storageModeShared),
                  let ib = dev.makeBuffer(bytes: m.indices, length: m.indices.count * 4, options: .storageModeShared) else { return }
            g.vertexBuffers.append(vb); g.indexBuffers.append(ib); g.indexCounts.append(m.indices.count)
        }
        g.draws = c.draws
        g.textures = c.draws.map { d in d.texture.flatMap { ProbeRenderer.copyTexture($0, device: dev) } }
        g.proxies = Array(c.proxies.prefix(ProbeRenderer.maxSpheres))
        g.center = c.center; g.radius = c.radius; g.height = c.height
        ProbeRenderer.prepareBakeGeometry(g, from: c, device: dev)
        lock.lock()
        character = g
        rebuildDrawUniforms()
        lock.unlock()
        scheduleBake()
    }

    /// World transform of the character's feet (nil hides it).
    func setPlacement(_ m: simd_float4x4?) {
        lock.lock()
        placement = m
        rebuildDrawUniforms()
        lock.unlock()
        scheduleBake()
    }

    func setLighting(_ l: ProbeLighting?) {
        guard let l else {
            lock.lock(); lighting = nil; lock.unlock()
            scheduleBake()
            return
        }
        lock.lock(); let dev = device; lock.unlock()
        guard let dev, let g = ProbeRenderer.makeLighting(l, device: dev) else { return }
        lock.lock(); lighting = g; lock.unlock()
        scheduleBake()
    }

    // MARK: resources (main thread)

    /// Call with `lock` held.
    private func rebuildDrawUniforms() {
        guard let dev = device, let c = character, let p = placement, !c.draws.isEmpty else { drawUniforms = nil; return }
        var f = [Float]()
        f.reserveCapacity(c.draws.count * 40)
        for (i, d) in c.draws.enumerated() {
            let model = p * d.transform
            ProbeRenderer.put(&f, model)
            ProbeRenderer.put(&f, model.inverse.transpose)
            f += [d.baseColor.x, d.baseColor.y, d.baseColor.z, d.usesVertexColor ? 1 : 0]
            f += [d.roughness, d.metallic, c.textures[i] != nil ? 1 : 0, 0]
        }
        drawUniforms = dev.makeBuffer(bytes: f, length: f.count * 4, options: .storageModeShared)
    }

    /// Every draw's vertices in character space, the zeroed bake stream, and (where supported) the ray-tracing
    /// acceleration structure over all the triangles.
    private static func prepareBakeGeometry(_ g: GPUCharacter, from c: RenderCharacter, device: MTLDevice) {
        let stride = RenderCharacter.vertexStride
        var input = [Float]()
        var indices = [UInt32]()
        var offset = 0
        for d in c.draws {
            let mesh = c.meshes[d.mesh]
            let count = mesh.vertices.count / stride
            let normalMatrix = d.transform.inverse.transpose
            g.bakeOffsets.append(offset)
            input.reserveCapacity(input.count + count * 8)
            for v in 0..<count {
                let b = v * stride
                let p = d.transform * simd_float4(mesh.vertices[b], mesh.vertices[b + 1], mesh.vertices[b + 2], 1)
                let n4 = normalMatrix * simd_float4(mesh.vertices[b + 3], mesh.vertices[b + 4], mesh.vertices[b + 5], 0)
                var n = simd_float3(n4.x, n4.y, n4.z)
                let len = simd_length(n)
                n = len > 0 ? n / len : simd_float3(0, 1, 0)
                input.append(p.x); input.append(p.y); input.append(p.z); input.append(1)
                input.append(n.x); input.append(n.y); input.append(n.z); input.append(0)
            }
            let base = UInt32(offset)
            for i in mesh.indices { indices.append(i + base) }
            offset += count
        }
        g.totalVertices = offset
        guard offset > 0 else { return }
        let zeros = [Float](repeating: 0, count: offset * 16)
        g.neutralBake = device.makeBuffer(bytes: zeros, length: zeros.count * 4, options: .storageModeShared)
        guard device.supportsRaytracing, !indices.isEmpty,
              let vb = device.makeBuffer(bytes: input, length: input.count * 4, options: .storageModeShared),
              let ib = device.makeBuffer(bytes: indices, length: indices.count * 4, options: .storageModeShared),
              let queue = device.makeCommandQueue() else { return }
        let geo = MTLAccelerationStructureTriangleGeometryDescriptor()
        geo.vertexBuffer = vb
        geo.vertexStride = 32
        geo.indexBuffer = ib
        geo.indexType = .uint32
        geo.triangleCount = indices.count / 3
        let desc = MTLPrimitiveAccelerationStructureDescriptor()
        desc.geometryDescriptors = [geo]
        let sizes = device.accelerationStructureSizes(descriptor: desc)
        guard let accel = device.makeAccelerationStructure(size: sizes.accelerationStructureSize),
              let scratch = device.makeBuffer(length: sizes.buildScratchBufferSize, options: .storageModePrivate),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeAccelerationStructureCommandEncoder() else { return }
        enc.build(accelerationStructure: accel, descriptor: desc, scratchBuffer: scratch, scratchBufferOffset: 0)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.error == nil else { return }
        g.bakeInput = vb
        g.accel = accel
    }

    private static func makeLighting(_ l: ProbeLighting, device: MTLDevice) -> GPULighting? {
        let w = l.width, h = l.height
        guard w > 0, h > 0, l.env.count >= w * h * 4, l.sh.count == 9 else { return nil }
        let mips = Int(floor(log2(Double(max(w, h))))) + 1
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: true)
        desc.usage = [.shaderRead, .renderTarget]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        var half = [Float16](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h * 4) { half[i] = Float16(max(0, min(l.env[i], 60000))) }
        half.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: w * 8)
        }
        if let queue = device.makeCommandQueue(), let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
        return GPULighting(env: tex, mipCount: mips, width: w, sh: l.sh, lights: Array(l.lights.prefix(maxLights)), fill: l.fillSamples)
    }

    private static let neutralRadiance: Float = 0.25

    /// Grey, even light for when no probe has been applied yet, so the character is at least visible.
    private static func makeNeutral(device: MTLDevice) -> GPULighting? {
        let radiance = neutralRadiance
        var l = ProbeLighting(name: "none", width: 4, height: 2, env: [Float](repeating: radiance, count: 4 * 2 * 4),
                              sh: [simd_float3](repeating: simd_float3(0, 0, 0), count: 9), lights: [],
                              probeCenter: simd_float3(0, 0, 0), exposureProduct: 0, wbGains: nil, floorRoughness: nil, floorAlbedo: nil)
        // constant radiance L: L00 = L * 0.282095 * 4 pi, convolved with pi  ->  E = L * pi in every direction
        l.sh[0] = simd_float3(repeating: radiance * 0.282095 * 4 * .pi * .pi)
        return makeLighting(l, device: device)
    }

    private static func copyTexture(_ r: TextureResource, device: MTLDevice) -> MTLTexture? {
        guard r.width > 0, r.height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: r.width, height: r.height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        do { try r.copy(to: tex) } catch { return nil }
        return tex
    }

    // MARK: ray-traced bake

    private struct ResolvedLight {
        var local: Bool
        /// Unit direction to the light from the character.
        var toLight: simd_float3
        var distance: Float
        var tanRadius: Float
        var light: KeyLight
    }

    /// Whether each light acts as a local source (with a position) or a distant one, seen from the character.
    private static func resolve(_ lights: [KeyLight], center: simd_float3, radius: Float) -> [ResolvedLight] {
        var out: [ResolvedLight] = []
        for l in lights.prefix(maxLights) {
            var local = l.distance != nil
            var toLight = l.direction
            var dist: Float = 0
            if local {
                let d = l.position - center
                dist = simd_length(d)
                if dist < radius * 1.6 { local = false } else { toLight = d / dist }
            }
            out.append(ResolvedLight(local: local, toLight: toLight, distance: dist, tanRadius: tan(l.angularRadius), light: l))
        }
        return out
    }

    /// Starts a new bake for the current character, placement and lights (any earlier result is dropped).
    private func scheduleBake() {
        lock.lock()
        generation += 1
        let gen = generation
        let character = self.character
        let placement = self.placement
        let lighting = self.lighting
        let dev = device
        lock.unlock()
        guard let character, let placement, let dev, character.accel != nil else { return }
        bakeQueue.async { [weak self] in
            self?.runBake(generation: gen, character: character, placement: placement, lighting: lighting, device: dev)
        }
    }

    private func setBakeNote(_ s: String) {
        lock.lock(); bakeNote = s; lock.unlock()
    }

    private func runBake(generation gen: Int, character: GPUCharacter, placement: simd_float4x4, lighting: GPULighting?, device: MTLDevice) {
        lock.lock(); let current = generation; lock.unlock()
        guard gen == current, let accel = character.accel, let input = character.bakeInput else { return }
        if bakeCommands == nil { bakeCommands = device.makeCommandQueue() }
        if bakeFloorPipeline == nil || bakeVertexPipeline == nil {
            do {
                let lib = try device.makeDefaultLibrary(bundle: .main)
                guard let ff = lib.makeFunction(name: "bakeFloor"), let vf = lib.makeFunction(name: "bakeVertices") else {
                    setBakeNote("ray tracing: kernels missing")
                    return
                }
                bakeFloorPipeline = try device.makeComputePipelineState(function: ff)
                bakeVertexPipeline = try device.makeComputePipelineState(function: vf)
            } catch {
                setBakeNote("ray tracing unavailable: \(error.localizedDescription)")
                return
            }
        }
        guard let queue = bakeCommands, let floorPipeline = bakeFloorPipeline, let vertexPipeline = bakeVertexPipeline else { return }

        // Everything in character space.
        let inverse = placement.inverse
        let scale = simd_length(simd_float3(placement.columns.0.x, placement.columns.0.y, placement.columns.0.z))
        func direction(_ d: simd_float3) -> simd_float3 {
            let v = inverse * simd_float4(d, 0)
            let n = simd_float3(v.x, v.y, v.z)
            let len = simd_length(n)
            return len > 0 ? n / len : simd_float3(0, 1, 0)
        }
        let c4 = placement * simd_float4(character.center, 1)
        let worldCenter = simd_float3(c4.x, c4.y, c4.z)
        let lights = ProbeRenderer.resolve(lighting?.lights ?? [], center: worldCenter, radius: character.radius * scale)
        let halfSize: Float = min(3.0, max(0.5, character.height * 2.5 + character.radius))
        var u: [Float] = [halfSize, Float(lights.count), 384, 96]
        var sizes: [Float] = []
        for i in 0..<4 {
            if i < lights.count {
                let l = lights[i]
                if l.local {
                    let p = inverse * simd_float4(l.light.position, 1)
                    u += [p.x, p.y, p.z, 1]
                    let probeDistance: Float = l.light.distance ?? l.distance
                    sizes += [probeDistance * l.tanRadius / max(scale, 1e-4), 0, 0, 0]
                } else {
                    let d = direction(l.toLight)
                    u += [d.x, d.y, d.z, 0]
                    sizes += [l.tanRadius, 0, 0, 0]
                }
            } else {
                u += [0, 1, 0, 0]
                sizes += [0, 0, 0, 0]
            }
        }
        u += sizes

        let n = ProbeRenderer.floorBakeSize
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: n, height: n, mipmapped: false)
        td.textureType = .type2DArray
        td.arrayLength = 4
        td.usage = [.shaderWrite, .shaderRead]
        guard let floorTex = device.makeTexture(descriptor: td),
              let uniforms = device.makeBuffer(bytes: u, length: u.count * 4, options: .storageModeShared),
              let result = device.makeBuffer(length: character.totalVertices * 64, options: .storageModeShared),
              let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            setBakeNote("ray tracing: out of memory")
            return
        }
        enc.setComputePipelineState(floorPipeline)
        enc.setTexture(floorTex, index: 0)
        enc.setAccelerationStructure(accel, bufferIndex: 0)
        enc.setBuffer(uniforms, offset: 0, index: 1)
        enc.dispatchThreads(MTLSize(width: n, height: n, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        enc.setComputePipelineState(vertexPipeline)
        enc.setAccelerationStructure(accel, bufferIndex: 0)
        enc.setBuffer(uniforms, offset: 0, index: 1)
        enc.setBuffer(input, offset: 0, index: 2)
        enc.setBuffer(result, offset: 0, index: 3)
        let group = min(64, vertexPipeline.maxTotalThreadsPerThreadgroup)
        enc.dispatchThreads(MTLSize(width: character.totalVertices, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: group, height: 1, depth: 1))
        enc.endEncoding()
        let start = CACurrentMediaTime()
        cb.commit()
        cb.waitUntilCompleted()
        if let e = cb.error {
            setBakeNote("ray tracing failed: \(e.localizedDescription)")
            return
        }
        let ms = (CACurrentMediaTime() - start) * 1000

        // Fill radiance as spherical harmonics in character space (what the occlusion transfer multiplies).
        var shChar = [simd_float3](repeating: simd_float3(0, 0, 0), count: 9)
        if let fill = lighting?.fill, fill.count >= 6 {
            var i = 0
            while i + 5 < fill.count {
                let d = direction(simd_float3(fill[i], fill[i + 1], fill[i + 2]))
                let b = ProbeLighting.basis(d)
                let c = simd_float3(fill[i + 3], fill[i + 4], fill[i + 5])
                for k in 0..<9 { shChar[k] += c * b[k] }
                i += 6
            }
        } else {
            shChar[0] = simd_float3(repeating: ProbeRenderer.neutralRadiance * 0.282095 * 4 * .pi)
        }
        let done = Bake(generation: gen, floor: floorTex, vertices: result, shChar: shChar, halfSize: halfSize)
        lock.lock()
        if gen == generation {
            bake = done
            bakeNote = String(format: "ray traced in %.0f ms", ms)
        }
        lock.unlock()
    }

    // MARK: math

    private static func put(_ f: inout [Float], _ m: simd_float4x4) {
        for c in [m.columns.0, m.columns.1, m.columns.2, m.columns.3] { f += [c.x, c.y, c.z, c.w] }
    }

    private static func lookAt(eye: simd_float3, target: simd_float3) -> (view: simd_float4x4, forward: simd_float3) {
        let f = simd_normalize(target - eye)
        let up: simd_float3 = abs(f.y) > 0.95 ? simd_float3(1, 0, 0) : simd_float3(0, 1, 0)
        let s = simd_normalize(simd_cross(f, up))
        let u = simd_cross(s, f)
        let m = simd_float4x4(columns: (simd_float4(s.x, u.x, -f.x, 0),
                                        simd_float4(s.y, u.y, -f.y, 0),
                                        simd_float4(s.z, u.z, -f.z, 0),
                                        simd_float4(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)))
        return (m, f)
    }

    private static func ortho(width: Float, near: Float, far: Float) -> simd_float4x4 {
        simd_float4x4(columns: (simd_float4(2 / width, 0, 0, 0),
                                simd_float4(0, 2 / width, 0, 0),
                                simd_float4(0, 0, -1 / (far - near), 0),
                                simd_float4(0, 0, -near / (far - near), 1)))
    }

    private static func perspective(fov: Float, near: Float, far: Float) -> simd_float4x4 {
        let s = 1 / tan(fov / 2)
        return simd_float4x4(columns: (simd_float4(s, 0, 0, 0),
                                       simd_float4(0, s, 0, 0),
                                       simd_float4(0, 0, far / (near - far), -1),
                                       simd_float4(0, 0, near * far / (near - far), 0)))
    }

    private static func isLinearStorage(_ f: MTLPixelFormat) -> Bool {
        switch f {
        case .bgra8Unorm_srgb, .rgba8Unorm_srgb, .rgba16Float, .rgba32Float, .bgra10_xr_srgb, .bgr10_xr_srgb: return true
        default: return false
        }
    }

    // MARK: render callback

    private static func blit(_ ctx: ARView.PostProcessContext) {
        guard let b = ctx.commandBuffer.makeBlitCommandEncoder() else { return }
        b.copy(from: ctx.sourceColorTexture, to: ctx.targetColorTexture)
        b.endEncoding()
    }

    private func setStatus(_ s: String) {
        lock.lock(); status = s; lock.unlock()
    }

    private func buildPipelines(device: MTLDevice, target: MTLPixelFormat) {
        pipelineFormat = target
        shadowPipeline = nil; mirrorPipeline = nil; mainPipeline = nil; screenPipeline = nil
        do {
            let lib = try device.makeDefaultLibrary(bundle: .main)
            let vd = MTLVertexDescriptor()
            vd.attributes[0].format = .float3; vd.attributes[0].offset = 0; vd.attributes[0].bufferIndex = 0
            vd.attributes[1].format = .float3; vd.attributes[1].offset = 12; vd.attributes[1].bufferIndex = 0
            vd.attributes[2].format = .float2; vd.attributes[2].offset = 24; vd.attributes[2].bufferIndex = 0
            vd.attributes[3].format = .float3; vd.attributes[3].offset = 32; vd.attributes[3].bufferIndex = 0
            vd.layouts[0].stride = RenderCharacter.vertexStride * 4
            // Ray-traced bake stream: 4 x float4 per vertex, in vertex buffer 3.
            for k in 0..<4 {
                vd.attributes[4 + k].format = .float4
                vd.attributes[4 + k].offset = k * 16
                vd.attributes[4 + k].bufferIndex = 3
            }
            vd.layouts[3].stride = 64

            func pipeline(_ vertex: String, _ fragment: String, color: MTLPixelFormat, depth: Bool, mesh: Bool, samples: Int) throws -> MTLRenderPipelineState {
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = lib.makeFunction(name: vertex)
                d.fragmentFunction = lib.makeFunction(name: fragment)
                d.colorAttachments[0].pixelFormat = color
                d.rasterSampleCount = samples
                if depth { d.depthAttachmentPixelFormat = .depth32Float }
                if mesh { d.vertexDescriptor = vd }
                return try device.makeRenderPipelineState(descriptor: d)
            }
            shadowPipeline = try pipeline("characterVertex", "shadowFragment", color: .r32Float, depth: true, mesh: true, samples: 1)
            mirrorPipeline = try pipeline("characterVertex", "characterFragment", color: .rgba16Float, depth: true, mesh: true, samples: 1)
            mainPipeline = try pipeline("characterVertex", "characterFragment", color: .rgba16Float, depth: true, mesh: true,
                                        samples: ProbeRenderer.sampleCount)
            screenPipeline = try pipeline("screenVertex", "screenFragment", color: target, depth: false, mesh: false, samples: 1)

            let greater = MTLDepthStencilDescriptor()
            greater.depthCompareFunction = .greater; greater.isDepthWriteEnabled = true
            depthGreater = device.makeDepthStencilState(descriptor: greater)
            let less = MTLDepthStencilDescriptor()
            less.depthCompareFunction = .less; less.isDepthWriteEnabled = true
            depthLess = device.makeDepthStencilState(descriptor: less)

            let sd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: ProbeRenderer.shadowSize, height: ProbeRenderer.shadowSize, mipmapped: false)
            sd.textureType = .type2DArray
            sd.arrayLength = ProbeRenderer.maxLights
            sd.usage = [.renderTarget, .shaderRead]
            shadowMaps = device.makeTexture(descriptor: sd)
            let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: ProbeRenderer.shadowSize, height: ProbeRenderer.shadowSize, mipmapped: false)
            dd.usage = [.renderTarget]
            dd.storageMode = .private
            shadowDepth = device.makeTexture(descriptor: dd)

            let wd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
            wd.usage = [.shaderRead]
            if let t = device.makeTexture(descriptor: wd) {
                var px: [UInt8] = [255, 255, 255, 255]
                t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
                whiteTexture = t
            }
            // Stand-in for the floor bake while none is ready (never sampled: the shader checks a flag first).
            let ed = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
            ed.textureType = .type2DArray
            ed.arrayLength = 4
            ed.usage = [.shaderRead]
            emptyBake = device.makeTexture(descriptor: ed)
            pipelineError = nil
        } catch {
            pipelineError = "shader setup failed: \(error.localizedDescription)"
        }
    }

    /// Copies the frame's LiDAR depth (and confidence) into textures the shaders read. False without LiDAR.
    private func uploadDepth(_ frame: ARFrame, device: MTLDevice) -> Bool {
        guard let data = frame.smoothedSceneDepth ?? frame.sceneDepth else { return false }
        let depth = data.depthMap
        guard CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return false }
        let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
        if arDepthTexture?.width != w || arDepthTexture?.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead]
            arDepthTexture = device.makeTexture(descriptor: d)
            let c = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
            c.usage = [.shaderRead]
            arConfidenceTexture = device.makeTexture(descriptor: c)
            // Until a confidence image arrives, treat every depth as high confidence (2).
            var high = [UInt8](repeating: 2, count: w * h)
            arConfidenceTexture?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &high, bytesPerRow: w)
            arDepthTimestamp = -1
        }
        guard let depthTexture = arDepthTexture, let confidenceTexture = arConfidenceTexture else { return false }
        if frame.timestamp == arDepthTimestamp { return true }
        arDepthTimestamp = frame.timestamp
        let region = MTLRegionMake2D(0, 0, w, h)
        CVPixelBufferLockBaseAddress(depth, .readOnly)
        if let base = CVPixelBufferGetBaseAddress(depth) {
            depthTexture.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: CVPixelBufferGetBytesPerRow(depth))
        }
        CVPixelBufferUnlockBaseAddress(depth, .readOnly)
        if let confidence = data.confidenceMap,
           CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8,
           CVPixelBufferGetWidth(confidence) == w, CVPixelBufferGetHeight(confidence) == h {
            CVPixelBufferLockBaseAddress(confidence, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(confidence) {
                confidenceTexture.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: CVPixelBufferGetBytesPerRow(confidence))
            }
            CVPixelBufferUnlockBaseAddress(confidence, .readOnly)
        }
        return true
    }

    private func ensureTargets(device: MTLDevice, width: Int, height: Int) {
        if let c = characterColor, c.width == width, c.height == height { return }
        let ms = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        ms.textureType = .type2DMultisample
        ms.sampleCount = ProbeRenderer.sampleCount
        ms.usage = [.renderTarget]
        ms.storageMode = .memoryless
        characterMSAA = device.makeTexture(descriptor: ms)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: width, height: height, mipmapped: false)
        d.textureType = .type2DMultisample
        d.sampleCount = ProbeRenderer.sampleCount
        d.usage = [.renderTarget]
        d.storageMode = .memoryless
        characterDepth = device.makeTexture(descriptor: d)
        let cc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        cc.usage = [.renderTarget, .shaderRead]
        cc.storageMode = .private
        characterColor = device.makeTexture(descriptor: cc)
        let mw = max(2, width / 2), mh = max(2, height / 2)
        let c = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: mw, height: mh, mipmapped: true)
        c.usage = [.renderTarget, .shaderRead]
        c.storageMode = .private
        mirrorColor = device.makeTexture(descriptor: c)
        let md = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: mw, height: mh, mipmapped: false)
        md.usage = [.renderTarget]
        md.storageMode = .private
        mirrorDepth = device.makeTexture(descriptor: md)
    }

    private func render(_ ctx: ARView.PostProcessContext) {
        let device = ctx.device
        let target = ctx.targetColorTexture
        if pipelineFormat != target.pixelFormat { buildPipelines(device: device, target: target.pixelFormat) }

        lock.lock()
        let character = self.character
        let placement = self.placement
        let draws = self.drawUniforms
        var light = self.lighting
        let hasProbe = light != nil
        if light == nil {
            if neutral == nil { neutral = ProbeRenderer.makeNeutral(device: device) }
            light = neutral
        }
        let s = self.settings
        var baked: Bake? = nil
        if let b = bake, b.generation == generation { baked = b }
        let note = bakeNote
        lock.unlock()

        guard let character, let placement, let draws, let light,
              let shadowPipeline, let mirrorPipeline, let mainPipeline, let screenPipeline,
              let depthGreater, let depthLess, let shadowMaps, let shadowDepth, let whiteTexture, let emptyBake,
              let neutralBake = character.neutralBake,
              let camera = arView?.cameraTransform.matrix else {
            ProbeRenderer.blit(ctx)
            if let e = pipelineError { setStatus(e) }
            return
        }
        ensureTargets(device: device, width: target.width, height: target.height)
        guard let characterMSAA, let characterDepth, let characterColor, let mirrorColor, let mirrorDepth else {
            ProbeRenderer.blit(ctx)
            return
        }
        frameCounter = frameCounter > 4000 ? 0 : frameCounter + 1

        // This frame's LiDAR depth, and how the camera image (which it is laid out like) sits in the view.
        var depthOn = false
        var toImage = CGAffineTransform.identity
        var toView = CGAffineTransform.identity
        if let frame = arView?.session.currentFrame {
            depthOn = uploadDepth(frame, device: device)
            toView = frame.displayTransform(for: .portrait, viewportSize: CGSize(width: target.width, height: target.height))
            toImage = toView.inverted()
        }
        let arDepth: MTLTexture = (depthOn ? arDepthTexture : nil) ?? whiteTexture
        let arConfidence: MTLTexture = (depthOn ? arConfidenceTexture : nil) ?? whiteTexture

        // Camera. RealityKit's projection is reverse-Z (near plane at depth 1) when P32 > 0.
        let P = ctx.projection
        let view = camera.inverse
        let viewProj = P * view
        let camPos = simd_float3(camera.columns.3.x, camera.columns.3.y, camera.columns.3.z)
        let reverseZ = P.columns.3.z > 0
        let cameraDepthState = reverseZ ? depthGreater : depthLess
        let cameraClearDepth: Double = reverseZ ? 0 : 1

        // Character in the world.
        let c4 = placement * simd_float4(character.center, 1)
        let center = simd_float3(c4.x, c4.y, c4.z)
        let scale = simd_length(simd_float3(placement.columns.0.x, placement.columns.0.y, placement.columns.0.z))
        let radius = character.radius * scale
        let height = character.height * scale
        let floorY = placement.columns.3.y
        let reach = min(5, max(1.0, height * 5 + radius))

        // Lights and their shadow cameras (shadow maps serve surfaces the bake doesn't cover).
        var lightFloats = [Float]()
        var shadowPasses: [(viewProj: simd_float4x4, eye: simd_float3, forward: simd_float3)] = []
        let lights = ProbeRenderer.resolve(light.lights, center: center, radius: radius)
        for i in 0..<ProbeRenderer.maxLights {
            guard i < lights.count else {
                lightFloats += [Float](repeating: 0, count: 32)
                continue
            }
            let r = lights[i]
            let l = r.light
            if r.local {
                let look = ProbeRenderer.lookAt(eye: l.position, target: center)
                let fov: Float = 2 * asin(min(0.95, radius * 1.15 / r.distance))
                let proj = ProbeRenderer.perspective(fov: fov, near: max(0.05, r.distance - radius * 1.5), far: r.distance + radius * 4)
                let vp = proj * look.view
                shadowPasses.append((vp, l.position, look.forward))
                ProbeRenderer.put(&lightFloats, vp)
                lightFloats += [l.position.x, l.position.y, l.position.z, 1]
                lightFloats += [look.forward.x, look.forward.y, look.forward.z, r.tanRadius]
                lightFloats += [l.irradiance.x, l.irradiance.y, l.irradiance.z, l.distance ?? r.distance]
                lightFloats += [l.position.x, l.position.y, l.position.z, 2 * tan(fov / 2)]
            } else {
                let eye = center + r.toLight * (radius * 6)
                let look = ProbeRenderer.lookAt(eye: eye, target: center)
                let width = radius * 2.3
                let proj = ProbeRenderer.ortho(width: width, near: 0.05, far: radius * 12)
                let vp = proj * look.view
                shadowPasses.append((vp, eye, look.forward))
                ProbeRenderer.put(&lightFloats, vp)
                lightFloats += [eye.x, eye.y, eye.z, 0]
                lightFloats += [look.forward.x, look.forward.y, look.forward.z, r.tanRadius]
                lightFloats += [l.irradiance.x, l.irradiance.y, l.irradiance.z, 1]
                lightFloats += [r.toLight.x, r.toLight.y, r.toLight.z, width]
            }
        }

        // Frame uniforms (layout: FrameUniforms in ProbeRenderer.metal).
        var f = [Float]()
        f.reserveCapacity(400)
        ProbeRenderer.put(&f, viewProj)
        ProbeRenderer.put(&f, view)
        ProbeRenderer.put(&f, camera)
        f += [P.columns.0.x, P.columns.1.y, P.columns.2.x, P.columns.2.y]
        f += [camPos.x, camPos.y, camPos.z, 0]
        f += [floorY, center.x, center.z, reach]
        let linear = ProbeRenderer.isLinearStorage(target.pixelFormat)
        f += [hasProbe ? s.exposureScale : 1, linear ? 1 : 0, s.floorRoughness, s.reflection]
        f += [Float(character.proxies.count), Float(lights.count), s.shadowStrength, s.contactStrength]
        f += [Float(target.width), Float(target.height), 1 / Float(target.width), 1 / Float(target.height)]
        f += [Float(light.mipCount), Float(light.width), height, s.debugView]
        f += [P.columns.3.z, P.columns.2.z, s.blackLevel, s.saturation]
        for i in 0..<9 { f += [light.sh[i].x, light.sh[i].y, light.sh[i].z, 0] }
        f += lightFloats
        for i in 0..<ProbeRenderer.maxSpheres {
            if i < character.proxies.count {
                let p = character.proxies[i]
                let w = placement * simd_float4(p.x, p.y, p.z, 1)
                f += [w.x, w.y, w.z, p.w * scale]
            } else {
                f += [0, 0, 0, 0]
            }
        }
        for i in 0..<9 {
            let c: simd_float3 = baked?.shChar[i] ?? simd_float3(0, 0, 0)
            f += [c.x, c.y, c.z, 0]
        }
        ProbeRenderer.put(&f, placement.inverse)
        let bakeHalf: Float = baked?.halfSize ?? 1
        let bakeOn: Float = baked != nil ? 1 : 0
        f += [bakeHalf, bakeOn, s.grain, frameCounter]
        f += [Float(toImage.a), Float(toImage.c), Float(toImage.tx), 0, Float(toImage.b), Float(toImage.d), Float(toImage.ty), 0]
        f += [Float(toView.a), Float(toView.c), Float(toView.tx), 0, Float(toView.b), Float(toView.d), Float(toView.ty), 0]
        f += [Float(arDepth.width), Float(arDepth.height), depthOn ? 1 : 0, depthOn && s.realOcclusion ? 1 : 0]

        // Pass uniforms: 0 camera, 1 mirrored camera, 2... shadow cameras (32 floats each).
        var pf = [Float]()
        ProbeRenderer.put(&pf, viewProj)
        pf += [camPos.x, camPos.y, camPos.z, 0, 0, 0, 0, 0, floorY, 0, 0, 0, 0, 0, 0, 0]
        ProbeRenderer.put(&pf, viewProj)
        pf += [camPos.x, camPos.y, camPos.z, 0, 0, 0, 0, 0, floorY, 1, 1, 0, 0, 0, 0, 0]
        for sp in shadowPasses {
            ProbeRenderer.put(&pf, sp.viewProj)
            pf += [sp.eye.x, sp.eye.y, sp.eye.z, 0, sp.forward.x, sp.forward.y, sp.forward.z, 0, floorY, 0, 0, 0, 0, 0, 0, 0]
        }
        guard let frameBuffer = device.makeBuffer(bytes: f, length: f.count * 4, options: .storageModeShared),
              let passBuffer = device.makeBuffer(bytes: pf, length: pf.count * 4, options: .storageModeShared) else {
            ProbeRenderer.blit(ctx)
            return
        }
        let passStride = 32 * 4
        let drawStride = 40 * 4
        let bakeStream: MTLBuffer = baked?.vertices ?? neutralBake
        let floorBake: MTLTexture = baked?.floor ?? emptyBake
        let cb = ctx.commandBuffer

        func drawCharacter(_ enc: MTLRenderCommandEncoder, pass: Int) {
            enc.setCullMode(.none)
            enc.setVertexBuffer(passBuffer, offset: pass * passStride, index: 1)
            enc.setFragmentBuffer(frameBuffer, offset: 0, index: 0)
            enc.setFragmentBuffer(passBuffer, offset: pass * passStride, index: 1)
            for (i, d) in character.draws.enumerated() {
                enc.setVertexBuffer(character.vertexBuffers[d.mesh], offset: 0, index: 0)
                enc.setVertexBuffer(draws, offset: i * drawStride, index: 2)
                enc.setVertexBuffer(bakeStream, offset: character.bakeOffsets[i] * 64, index: 3)
                enc.setFragmentBuffer(draws, offset: i * drawStride, index: 2)
                enc.setFragmentTexture(character.textures[i] ?? whiteTexture, index: 3)
                enc.drawIndexedPrimitives(type: .triangle, indexCount: character.indexCounts[d.mesh], indexType: .uint32,
                                          indexBuffer: character.indexBuffers[d.mesh], indexBufferOffset: 0)
            }
        }

        // 1. Shadow maps: distance from each light to the character.
        for (i, _) in shadowPasses.enumerated() {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = shadowMaps
            rp.colorAttachments[0].slice = i
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 1e6, green: 0, blue: 0, alpha: 0)
            rp.colorAttachments[0].storeAction = .store
            rp.depthAttachment.texture = shadowDepth
            rp.depthAttachment.loadAction = .clear
            rp.depthAttachment.clearDepth = 1
            rp.depthAttachment.storeAction = .dontCare
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { continue }
            enc.setRenderPipelineState(shadowPipeline)
            enc.setDepthStencilState(depthLess)
            drawCharacter(enc, pass: 2 + i)
            enc.endEncoding()
        }

        // 2. The character mirrored in the floor, for its reflection.
        do {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = mirrorColor
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rp.colorAttachments[0].storeAction = .store
            rp.depthAttachment.texture = mirrorDepth
            rp.depthAttachment.loadAction = .clear
            rp.depthAttachment.clearDepth = cameraClearDepth
            rp.depthAttachment.storeAction = .dontCare
            if let enc = cb.makeRenderCommandEncoder(descriptor: rp) {
                if s.reflection > 0.001 {
                    enc.setRenderPipelineState(mirrorPipeline)
                    enc.setDepthStencilState(cameraDepthState)
                    enc.setFragmentTexture(light.env, index: 0)
                    enc.setFragmentTexture(shadowMaps, index: 1)
                    enc.setFragmentTexture(ctx.sourceDepthTexture, index: 2)
                    enc.setFragmentTexture(arDepth, index: 4)
                    enc.setFragmentTexture(arConfidence, index: 5)
                    enc.setFragmentTexture(ctx.sourceColorTexture, index: 6)
                    drawCharacter(enc, pass: 1)
                }
                enc.endEncoding()
            }
            if s.reflection > 0.001, let b = cb.makeBlitCommandEncoder() {
                b.generateMipmaps(for: mirrorColor)
                b.endEncoding()
            }
        }

        // 3. The character, anti-aliased, into its own texture (linear radiance, coverage in alpha).
        do {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = characterMSAA
            rp.colorAttachments[0].resolveTexture = characterColor
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rp.colorAttachments[0].storeAction = .multisampleResolve
            rp.depthAttachment.texture = characterDepth
            rp.depthAttachment.loadAction = .clear
            rp.depthAttachment.clearDepth = cameraClearDepth
            rp.depthAttachment.storeAction = .dontCare
            if let enc = cb.makeRenderCommandEncoder(descriptor: rp) {
                enc.setRenderPipelineState(mainPipeline)
                enc.setDepthStencilState(cameraDepthState)
                enc.setFragmentTexture(light.env, index: 0)
                enc.setFragmentTexture(shadowMaps, index: 1)
                enc.setFragmentTexture(ctx.sourceDepthTexture, index: 2)
                enc.setFragmentTexture(arDepth, index: 4)
                enc.setFragmentTexture(arConfidence, index: 5)
                enc.setFragmentTexture(ctx.sourceColorTexture, index: 6)
                drawCharacter(enc, pass: 0)
                enc.endEncoding()
            }
        }

        // 4. Full screen: camera frame x (light with the character / light without it) on the real surfaces,
        //    the floor reflection, then the character on top.
        do {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = target
            rp.colorAttachments[0].loadAction = .dontCare
            rp.colorAttachments[0].storeAction = .store
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { ProbeRenderer.blit(ctx); return }
            enc.setRenderPipelineState(screenPipeline)
            enc.setFragmentBuffer(frameBuffer, offset: 0, index: 0)
            enc.setFragmentTexture(ctx.sourceColorTexture, index: 0)
            enc.setFragmentTexture(ctx.sourceDepthTexture, index: 1)
            enc.setFragmentTexture(shadowMaps, index: 2)
            enc.setFragmentTexture(mirrorColor, index: 3)
            enc.setFragmentTexture(floorBake, index: 4)
            enc.setFragmentTexture(characterColor, index: 5)
            enc.setFragmentTexture(arDepth, index: 6)
            enc.setFragmentTexture(arConfidence, index: 7)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }

        // Where the character is on screen (-1...1 is inside the frame) and how far away.
        let clip = viewProj * simd_float4(center, 1)
        var whereText = "\(character.name) behind camera"
        if clip.w > 0.01 {
            whereText = String(format: "%@ at (%.1f, %.1f) %.1f m", character.name, clip.x / clip.w, clip.y / clip.w, clip.w)
        }
        var rayText = "baking…"
        if baked != nil { rayText = note } else if character.accel == nil { rayText = "no ray tracing" } else if !note.isEmpty && !note.hasPrefix("ray traced") { rayText = note }
        let lightText = "\(lights.count) light" + (lights.count == 1 ? "" : "s") + (hasProbe ? "" : " · no probe")
        let expText = String(format: "exp %.2f", s.exposureScale)
        let depthText = depthOn ? (s.realOcclusion ? "depth \(arDepth.width)x\(arDepth.height)" : "occlusion off") : "no depth"
        setStatus([whereText, rayText, lightText, expText, depthText].joined(separator: " · "))
    }
}
