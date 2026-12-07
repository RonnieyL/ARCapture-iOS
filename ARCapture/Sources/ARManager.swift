import Foundation
import ARKit
import RealityKit
import AVFoundation
import SwiftUI
import simd
import ImageIO
import ReplayKit

/// JSON null for missing values.
func opt(_ v: Any?) -> Any { v ?? NSNull() }

enum Mode: Int, CaseIterable {
    case scan, light, record
    var title: String { ["Scan", "Light", "Record"][rawValue] }
    var icon: String { ["cube.transparent", "sun.max", "record.circle"][rawValue] }
}

struct Dot: Identifiable {
    let id: Int
    let x: CGFloat
    let y: CGFloat
    let state: Int   // 0 to do, 1 done, 2 capturing now
}

private struct SpatialProbeEnvironment {
    let center: simd_float3
    let environment: EnvironmentResource
    let name: String
}

/// Everything the overlays show, published from the frame queue at ~15 Hz.
struct LiveState {
    var tracking = "Starting"
    var trackingOK = false
    var formatText = ""
    // scan
    var scanning = false
    var keyframes = 0
    var floor: Float = 0
    var walls: Float = 0
    var ceiling: Float = 0
    var total: Float = 0
    var hint = "Tap start, then walk slowly around the room"
    // light
    var probeActive = false
    var near = false
    var distance: Float = 0
    var heightDelta: Float = 0
    var targetsDone = 0
    var targetsTotal = 0
    var capturing = false
    var dots: [Dot] = []
    var arrowAngle: Double? = nil
    var lightHint = "Aim the crosshair at the spot where the CG goes"
    // record
    var recording = false
    var recFrames = 0
    var recDropped = 0
    var recSeconds: Double = 0
    var depthOK = false
    /// Captured image size in sensor (landscape) orientation.
    var imageWH = CGSize(width: 3840, height: 2160)
    /// Width / height of the upright (portrait) camera image.
    var portraitAspect: CGFloat { imageWH.height / max(imageWH.width, 1) }
    /// Highest zoom at which the 1080x1920 delivery crop still has at least one sensor pixel per output pixel.
    var losslessZoom: CGFloat { 1 / max(1080 / max(imageWH.height, 1), 1920 / max(imageWH.width, 1)) }
    // world alignment
    var relocalizing = false
    var aligned: String? = nil
}

final class ARManager: NSObject, ObservableObject, ARSessionDelegate {
    static let shared = ARManager()

    let arView: ARView
    @Published var live = LiveState()
    @Published var toast: String? = nil
    @Published private(set) var mode: Mode = .scan
    @Published private(set) var characterPlacementActive = false
    @Published private(set) var characterPlaced = false
    @Published private(set) var probeLightingActive = false
    @Published private(set) var probeHDRProcessing = false

    // probe settings (main thread)
    @Published var evs: [Double] = [0, -3, -6]
    // record settings (main thread)
    @Published var lockExposureForTakes = true
    @Published var takeLabel = ""
    /// Digital zoom for takes. The video always keeps the full sensor frame; the Record viewfinder shows the
    /// centred 9:16 crop at this zoom, and meta.json records it so the pipeline makes the same crop.
    @Published private(set) var zoom: CGFloat = 1
    static let zoomRange: ClosedRange<CGFloat> = 1...3
    static let zoomPresets: [CGFloat] = [1, 1.5, 2, 3]

    private let frameQueue = DispatchQueue(label: "capture.frames", qos: .userInteractive)
    private let statsQueue = DispatchQueue(label: "capture.stats", qos: .utility)
    private let store = ProjectStore.shared
    private let exposure = ExposureControl()

    private var use4K = true
    private var viewport = CGSize(width: 390, height: 844)
    private var lastPublish: Double = 0
    private var shadow = LiveState()          // frame-queue copy of `live`
    /// Changes on every tracking reset, so captures can tell whether they share a coordinate frame.
    private var epoch = UUID().uuidString
    private var alignedScan: String? = nil
    private var relocalizing = false
    private var characterAnchor: AnchorEntity?
    private var characterAnimationPlayback: AnimationPlaybackController?
    private var probeLightEntity: Entity?
    private var probeLightAnchor: AnchorEntity?
    private var spatialProbeEnvironments: [SpatialProbeEnvironment] = []
    private var replayKitRecording = false
    private var compositeOutputURL: URL?

    override init() {
        arView = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        super.init()
        arView.renderOptions = [.disableMotionBlur, .disableDepthOfField, .disableCameraGrain, .disableHDR]
        arView.environment.sceneUnderstanding.options.insert(.occlusion)
        arView.session.delegate = self
        arView.session.delegateQueue = frameQueue
        UIApplication.shared.isIdleTimerDisabled = true
        AVAudioApplication.requestRecordPermission { _ in }
    }

    // MARK: session configuration

    private func makeConfig(_ m: Mode, map: ARWorldMap? = nil) -> ARWorldTrackingConfiguration {
        let c = ARWorldTrackingConfiguration()
        c.isLightEstimationEnabled = true
        if use4K, let f = ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution {
            c.videoFormat = f
        }
        c.videoHDRAllowed = false
        c.isAutoFocusEnabled = true
        c.environmentTexturing = .none
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            c.frameSemantics.insert(.sceneDepth)
        }
        switch m {
        case .scan:
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
                c.sceneReconstruction = .meshWithClassification
            }
        case .light:
            c.planeDetection = [.horizontal]
        case .record:
            c.planeDetection = [.horizontal]
            c.environmentTexturing = .automatic
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                c.sceneReconstruction = .mesh
            }
            if ARWorldTrackingConfiguration.supportsFrameSemantics([.sceneDepth, .personSegmentationWithDepth]) {
                c.frameSemantics.insert(.personSegmentationWithDepth)
            }
        }
        c.initialWorldMap = map
        return c
    }

    func start() {
        arView.session.run(makeConfig(mode))
        applyDebug()
        offerRelocalization()
    }

    func setMode(_ m: Mode) {
        guard m != mode else { return }
        mode = m
        if m != .record { clearCharacter() }
        if m != .light { clearProbeVisuals() }   // the probe marker and floor disc belong to the Light tab only
        arView.session.run(makeConfig(m))   // no reset: keeps the same world frame
        applyDebug()
    }

    private func applyDebug() {
        arView.debugOptions = mode == .scan && live.scanning ? [.showSceneUnderstanding] : []
    }

    func setViewport(_ s: CGSize) { frameQueue.async { self.viewport = s } }

    /// Main thread. Locked while a take is recording, so one take has one crop.
    func setZoom(_ z: CGFloat) {
        guard !live.recording else { return }
        zoom = min(max(z, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
    }

    /// Begin or cancel tap-to-place in the live Record viewfinder.
    func beginCharacterPlacement() {
        guard mode == .record, !live.recording else { return }
        if characterPlacementActive {
            characterPlacementActive = false
            showToast("Placement cancelled")
        } else {
            characterPlacementActive = true
            showToast("Tap the ground where the character should stand")
        }
    }

    /// Places a lightweight placeholder character at the horizontal surface under the tap.
    @MainActor
    func placeCharacter(at point: CGPoint) {
        guard mode == .record, characterPlacementActive, !live.recording else { return }
        guard let hit = arView.raycast(from: point, allowing: .estimatedPlane, alignment: .horizontal).first else {
            showToast("Point at a visible ground surface and try again")
            return
        }

        clearCharacter()
        let position = hit.worldTransform.columns.3
        let anchor = AnchorEntity(world: hit.worldTransform)
        let character: Entity
        do {
            character = try Entity.load(named: "CharacterIdle")
        } catch {
            showToast("Couldn’t load the fox model: \(error.localizedDescription)")
            return
        }
        FoxMaterialSupport.makeMetallic(character)
        if !FoxShadowSupport.install(on: character) {
            anchor.addChild(CharacterInteraction.makeFloorShadow())
        }
        if #available(iOS 18.0, *), probeLightingActive, let probeLightEntity {
            FoxMaterialSupport.receiveImageBasedLight(on: character, from: probeLightEntity)
        }
        if let camera = arView.session.currentFrame?.camera.transform.columns.3 {
            let dx = camera.x - position.x
            let dz = camera.z - position.z
            if abs(dx) + abs(dz) > 0.001 {
                character.orientation = simd_quatf(angle: atan2(-dx, -dz), axis: simd_float3(0, 1, 0))
            }
        }
        anchor.addChild(character)
        arView.scene.addAnchor(anchor)
        characterAnchor = anchor
        if let owner = Self.animationOwner(in: character), let clip = owner.availableAnimations.first {
            characterAnimationPlayback = owner.playAnimation(clip.repeat(duration: .infinity))
        }
        if #available(iOS 18.0, *) {
            applySpatialProbeBlend(at: simd_float3(position.x, position.y, position.z))
        }
        characterPlaced = true
        characterPlacementActive = false
        showToast("Character placed · move it with Place Character")
    }

    func removeCharacter() {
        clearCharacter()
        showToast("Character removed")
    }

    /// Loads all probe environments sharing the current ARKit coordinate frame.
    func applySpatialProbeLighting() {
        guard #available(iOS 18.0, *) else {
            showToast("Probe HDR lighting needs iOS 18; ARKit lighting is active")
            return
        }
        let currentKey = frameQueue.sync {
            alignedScan.map { "scan:\($0)" } ?? "epoch:\(epoch)"
        }
        var locations: [(folder: URL, center: simd_float3)] = []
        for folder in store.items(.light) {
            let metaURL = folder.appendingPathComponent("probe.json")
            guard let data = try? Data(contentsOf: metaURL),
                  let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let center = meta["probe_center"] as? [Double], center.count == 3,
                  let world = meta["world"] as? [String: Any] else { continue }
            let key = (world["aligned_scan"] as? String).map { "scan:\($0)" }
                ?? (world["epoch"] as? String).map { "epoch:\($0)" }
            guard key == currentKey else { continue }
            let hdr = folder.appendingPathComponent("probe.hdr")
            let preview = folder.appendingPathComponent("probe_preview.png")
            let frames = folder.appendingPathComponent("frames.jsonl")
            guard FileManager.default.fileExists(atPath: hdr.path)
                    || FileManager.default.fileExists(atPath: preview.path)
                    || FileManager.default.fileExists(atPath: frames.path) else { continue }
            locations.append((folder, simd_float3(Float(center[0]), Float(center[1]), Float(center[2]))))
        }
        guard !locations.isEmpty else {
            showToast("No probes aligned to this scan/session. Capture probes after Align.")
            return
        }
        probeHDRProcessing = true
        showToast("Preparing \(locations.count) aligned lighting probes")
        FrameIO.ioQueue.async {
            do {
                for item in locations {
                    let hdr = item.folder.appendingPathComponent("probe.hdr")
                    let preview = item.folder.appendingPathComponent("probe_preview.png")
                    let frames = item.folder.appendingPathComponent("frames.jsonl")
                    let missingOutput = !FileManager.default.fileExists(atPath: hdr.path)
                        || !FileManager.default.fileExists(atPath: preview.path)
                    if missingOutput && FileManager.default.fileExists(atPath: frames.path) {
                        try ProbeHDRIProcessor.generate(in: item.folder)
                    }
                }
                let ready = locations.filter {
                    FileManager.default.fileExists(atPath: $0.folder.appendingPathComponent("probe.hdr").path)
                        || FileManager.default.fileExists(atPath: $0.folder.appendingPathComponent("probe_preview.png").path)
                }
                DispatchQueue.main.async {
                    self.probeHDRProcessing = false
                    self.loadProbeLighting(from: ready)
                }
            } catch {
                DispatchQueue.main.async {
                    self.probeHDRProcessing = false
                    self.showToast("Couldn’t build probe panorama: \(error.localizedDescription)")
                }
            }
        }
    }

    private func loadProbeLighting(from locations: [(folder: URL, center: simd_float3)]) {
        guard #available(iOS 18.0, *) else { return }
        Task { @MainActor in
            var loaded: [SpatialProbeEnvironment] = []
            for item in locations {
                let name = item.folder.lastPathComponent
                let hdrURL = item.folder.appendingPathComponent("probe.hdr")
                let previewURL = item.folder.appendingPathComponent("probe_preview.png")
                var environment: EnvironmentResource?

                // Decode our RGBE Radiance file directly. ImageIO doesn't reliably decode .hdr
                // on iOS, so ProbeHDRIProcessor builds a float, extended-linear CGImage itself.
                if let hdrImage = ProbeHDRIProcessor.loadHDRImage(at: hdrURL) {
                    environment = try? await EnvironmentResource(
                        equirectangular: hdrImage,
                        withName: "\(name)-HDR-\(UUID().uuidString)"
                    )
                }

                // Keep old captures and unsupported HDR import paths usable through the preview PNG.
                if environment == nil,
                   let source = CGImageSourceCreateWithURL(previewURL as CFURL, nil),
                   let previewImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    environment = try? await EnvironmentResource(
                        equirectangular: previewImage,
                        withName: "\(name)-preview-\(UUID().uuidString)"
                    )
                }
                guard let environment else { continue }
                loaded.append(SpatialProbeEnvironment(center: item.center, environment: environment,
                                                      name: name))
            }
            guard !loaded.isEmpty else { self.showToast("Couldn’t read any probe preview images"); return }
            self.spatialProbeEnvironments = loaded
            let light = self.probeLightEntity ?? Entity()
            if let old = self.probeLightAnchor { self.arView.scene.removeAnchor(old) }
            let anchor = AnchorEntity(world: .zero)
            anchor.addChild(light)
            self.arView.scene.addAnchor(anchor)
            self.probeLightEntity = light
            self.probeLightAnchor = anchor
            if let model = self.characterAnchor?.children.first {
                FoxMaterialSupport.receiveImageBasedLight(on: model, from: light)
            }
            if let p = self.characterAnchor?.position(relativeTo: nil) {
                self.applySpatialProbeBlend(at: p)
            }
            self.probeLightingActive = true
            self.showToast("Loaded \(loaded.count) spatial probes")
        }
    }

    /// Blend the closest two captured environment maps, favoring the nearer probe.
    @available(iOS 18.0, *)
    private func applySpatialProbeBlend(at position: simd_float3) {
        guard !spatialProbeEnvironments.isEmpty, let light = probeLightEntity else { return }
        let nearest = spatialProbeEnvironments.sorted {
            simd_distance($0.center, position) < simd_distance($1.center, position)
        }
        let source: ImageBasedLightComponent.Source
        if nearest.count == 1 {
            source = .single(nearest[0].environment)
        } else {
            let d0 = simd_distance(nearest[0].center, position)
            let d1 = simd_distance(nearest[1].center, position)
            let t = d0 + d1 > 0.001 ? d0 / (d0 + d1) : 0
            source = .blend(nearest[0].environment, nearest[1].environment, t)
        }
        light.components.set(ImageBasedLightComponent(source: source, intensityExponent: 0))
    }

    private func clearCharacter() {
        characterAnimationPlayback?.stop()
        characterAnimationPlayback = nil
        if let characterAnchor { arView.scene.removeAnchor(characterAnchor) }
        characterAnchor = nil
        characterPlaced = false
        characterPlacementActive = false
    }

    private static func animationOwner(in entity: Entity) -> Entity? {
        if !entity.availableAnimations.isEmpty { return entity }
        return entity.children.lazy.compactMap { animationOwner(in: $0) }.first
    }

    /// Small matte teddy placeholder so the live placement path works before a production USDZ is added.
    private static func makePlaceholderCharacter() -> Entity {
        let root = Entity()
        func plush(_ color: UIColor, metallic: Float = 1.0, roughness: Float = 0.04) -> PhysicallyBasedMaterial {
            var material = PhysicallyBasedMaterial()
            material.baseColor = .init(tint: color)
            material.roughness = .init(floatLiteral: roughness)
            material.metallic = .init(floatLiteral: metallic)
            return material
        }
        let fur = plush(UIColor(red: 0.58, green: 0.34, blue: 0.17, alpha: 1))
        let muzzle = plush(UIColor(red: 0.82, green: 0.65, blue: 0.45, alpha: 1))
        let dark = plush(UIColor(white: 0.045, alpha: 1))

        func sphere(_ radius: Float, _ position: SIMD3<Float>, _ material: PhysicallyBasedMaterial, scale: SIMD3<Float> = SIMD3<Float>(repeating: 1)) {
            let part = ModelEntity(mesh: .generateSphere(radius: radius), materials: [material])
            part.position = position
            part.scale = scale
            root.addChild(part)
        }
        // A ~46 cm figure: round body, oversized head, ears, paws, muzzle and eyes.
        sphere(0.14, SIMD3<Float>(0, 0.17, 0), fur, scale: SIMD3<Float>(0.88, 1.0, 0.72))
        sphere(0.115, SIMD3<Float>(0, 0.35, 0), fur, scale: SIMD3<Float>(1.0, 0.94, 0.88))
        for x in [Float(-0.083), 0.083] {
            sphere(0.047, SIMD3<Float>(x, 0.435, 0), fur)
            sphere(0.014, SIMD3<Float>(x * 0.55, 0.365, -0.099), dark)
            sphere(0.060, SIMD3<Float>(x * 1.55, 0.19, 0), fur, scale: SIMD3<Float>(1.0, 0.78, 0.8))
            sphere(0.068, SIMD3<Float>(x * 1.35, 0.055, -0.025), fur, scale: SIMD3<Float>(1.1, 0.65, 1.0))
        }
        sphere(0.050, SIMD3<Float>(0, 0.322, -0.086), muzzle, scale: SIMD3<Float>(1.0, 0.72, 0.72))
        sphere(0.014, SIMD3<Float>(0, 0.34, -0.124), dark, scale: SIMD3<Float>(1.2, 0.8, 0.65))
        return root
    }

    /// If the folder has a scan with a world map and this session isn't aligned to it, say so.
    func offerRelocalization() {
        if let scan = store.latestScanWithMap(), alignedScan != scan.lastPathComponent {
            showToast("Tap \u{201C}Align\u{201D} to snap to \(scan.lastPathComponent)")
        }
    }

    var canAlign: Bool { store.latestScanWithMap() != nil }

    func relocalize() {
        guard let scan = store.latestScanWithMap(),
              let data = try? Data(contentsOf: scan.appendingPathComponent("worldmap.arexperience")),
              let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data) else {
            showToast("No saved scan map in this folder")
            return
        }
        clearCharacter()
        let name = scan.lastPathComponent
        frameQueue.async {
            self.epoch = UUID().uuidString
            self.alignedScan = nil
            self.relocalizing = true
            self.pendingAlign = name
        }
        arView.scene.anchors.removeAll()
        probeVisuals = []
        arView.session.run(makeConfig(mode, map: map), options: [.resetTracking, .removeExistingAnchors])
        showToast("Look around the scanned area to align")
    }
    private var pendingAlign: String? = nil

    private func worldRef() -> [String: Any] {
        ["epoch": epoch, "aligned_scan": opt(alignedScan), "convention": "ARKit world: metres, +Y up (gravity); pose_c2w column-major; camera looks down -Z, +Y up, sensor landscape"]
    }

    func showToast(_ s: String) {
        DispatchQueue.main.async {
            self.toast = s
            let mine = s
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { if self.toast == mine { self.toast = nil } }
        }
    }

    private func haptic() {
        DispatchQueue.main.async { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }

    // MARK: ARSessionDelegate (frame queue)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let cam = frame.camera
        switch cam.trackingState {
        case .normal:
            shadow.tracking = "Tracking"
            shadow.trackingOK = true
            if relocalizing, let name = pendingAlign {
                relocalizing = false
                alignedScan = name
                pendingAlign = nil
                showToast("Aligned to \(name)")
            }
        case .notAvailable:
            shadow.tracking = "No tracking"; shadow.trackingOK = false
        case .limited(let r):
            shadow.trackingOK = false
            switch r {
            case .excessiveMotion: shadow.tracking = "Slow down"
            case .insufficientFeatures: shadow.tracking = "Need more detail or light"
            case .initializing: shadow.tracking = "Initialising"
            case .relocalizing: shadow.tracking = "Aligning to scan"
            @unknown default: shadow.tracking = "Limited"
            }
        }
        shadow.relocalizing = relocalizing
        shadow.aligned = alignedScan
        let res = cam.imageResolution
        shadow.formatText = "\(Int(res.width))\u{00D7}\(Int(res.height))"
        shadow.imageWH = res
        shadow.depthOK = frame.sceneDepth != nil

        switch mode {
        case .scan: scanFrame(frame)
        case .light: lightFrame(frame)
        case .record: recordFrame(frame)
        }

        if frame.timestamp - lastPublish > 1.0 / 15.0 {
            lastPublish = frame.timestamp
            let snap = shadow
            DispatchQueue.main.async { self.live = snap }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        if use4K {
            use4K = false
            DispatchQueue.main.async {
                self.arView.session.run(self.makeConfig(self.mode))
                self.showToast("4K not available with depth here, using the default format")
            }
        } else {
            showToast("AR error: \(error.localizedDescription)")
        }
    }

    /// Switching to another app (e.g. the Camera app) interrupts the session. Asking ARKit to relocalize
    /// afterwards snaps it back into the same coordinate frame, so the alignment to the scan survives.
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }

    func sessionWasInterrupted(_ session: ARSession) {
        showToast("Paused. When you come back, look around until it says Tracking (or tap Align)")
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        showToast("Re-aligning: look around the scanned area")
    }

    // MARK: - Scan

    private var scanDir: URL?
    private var scanFrames: AppendFile?
    private var lastKF: (t: Double, pos: simd_float3, fwd: simd_float3)?
    private var pendingJPEG = 0
    private var lastStats: Double = 0
    private var statsBusy = false

    func toggleScan() {
        if live.scanning { stopScan() } else { startScan() }
    }

    private func startScan() {
        clearCharacter()
        let dir = store.newItem(.scans)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("images"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("depth"), withIntermediateDirectories: true)
        frameQueue.async {
            self.scanDir = dir
            self.scanFrames = AppendFile(dir.appendingPathComponent("frames.jsonl"))
            self.lastKF = nil
            self.lastStats = -1   // armed by this scan's first frame (see scanFrame)
            self.shadow.keyframes = 0
            self.shadow.scanning = true
            self.shadow.floor = 0; self.shadow.walls = 0; self.shadow.ceiling = 0; self.shadow.total = 0
            self.shadow.hint = self.scanHint()
        }
        live.scanning = true
        // Every scan starts from an empty mesh: drop the reconstruction and every ARKit anchor from earlier scans
        // and modes, and any leftover RealityKit visuals. No .resetTracking, so the world frame (and `epoch`) stay.
        arView.scene.anchors.removeAll()
        probeVisuals = []
        arView.session.run(makeConfig(.scan), options: [.resetSceneReconstruction, .removeExistingAnchors])
        applyDebug()
    }

    private func stopScan() {
        live.scanning = false
        applyDebug()
        frameQueue.async {
            self.shadow.scanning = false
            guard let dir = self.scanDir else { return }
            self.scanFrames?.close()
            self.scanFrames = nil
            self.scanDir = nil
            let anchors = (self.arView.session.currentFrame?.anchors ?? []).compactMap { $0 as? ARMeshAnchor }
            let keyframes = self.shadow.keyframes
            let ref = self.worldRef()
            let ep = self.epoch
            self.showToast("Saving scan…")
            FrameIO.ioQueue.async {
                let counts = (try? MeshExporter.export(anchors, to: dir)) ?? (0, 0)
                self.arView.session.getCurrentWorldMap { map, _ in
                    var hasMap = false
                    if let map = map, let data = try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true) {
                        try? data.write(to: dir.appendingPathComponent("worldmap.arexperience"))
                        hasMap = true
                    }
                    FrameIO.writeJSON([
                        "kind": "scan",
                        "created": ISO8601DateFormatter().string(from: Date()),
                        "keyframes": keyframes,
                        "mesh_vertices": counts.0,
                        "mesh_faces": counts.1,
                        "has_worldmap": hasMap,
                        "world": ref,
                        "files": ["mesh.obj", "mesh_classes.u8", "frames.jsonl", "images/*.jpg", "depth/*.u16 (+ .conf.u8)", "worldmap.arexperience"],
                    ], to: dir.appendingPathComponent("meta.json"))
                    // A scan made in this session defines the frame everything after it lives in.
                    self.frameQueue.async {
                        if self.epoch == ep { self.alignedScan = dir.lastPathComponent }
                    }
                    DispatchQueue.main.async { self.store.revision += 1 }
                    self.showToast("Saved \(dir.lastPathComponent) · \(counts.1) faces")
                }
            }
        }
    }

    private func scanFrame(_ frame: ARFrame) {
        guard shadow.scanning, let dir = scanDir else { return }
        let t = frame.timestamp
        let m = frame.camera.transform
        let pos = simd_float3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let fwd = -simd_float3(m.columns.2.x, m.columns.2.y, m.columns.2.z)

        // Keyframes: every 0.15 m or 12 degrees (at most ~4 per second), and at least every 2 s.
        var take = false
        if let k = lastKF {
            let dt = t - k.t
            let moved = simd_distance(pos, k.pos)
            let turned = acos(max(-1, min(1, simd_dot(fwd, k.fwd)))) * 180 / .pi
            take = dt > 0.25 && (moved > 0.15 || turned > 12 || dt > 2.0)
        } else {
            take = true
        }
        if take && pendingJPEG < 3 && frame.camera.trackingState == .normal {
            lastKF = (t, pos, fwd)
            let idx = shadow.keyframes
            shadow.keyframes += 1
            var meta = FrameIO.cameraMeta(frame)
            meta["index"] = idx
            meta["image"] = String(format: "images/%05ld.jpg", idx)
            if let d = frame.sceneDepth {
                let (data, w, h) = FrameIO.depthMillimetres(d.depthMap)
                try? data.write(to: dir.appendingPathComponent(String(format: "depth/%05ld.u16", idx)))
                if let c = d.confidenceMap {
                    let (cd, _, _) = FrameIO.bytes8(c)
                    try? cd.write(to: dir.appendingPathComponent(String(format: "depth/%05ld.conf.u8", idx)))
                }
                meta["depth"] = String(format: "depth/%05ld.u16", idx)
                meta["depth_wh"] = [w, h]
            }
            scanFrames?.appendLine(meta)
            let pb = frame.capturedImage
            pendingJPEG += 1
            let url = dir.appendingPathComponent(String(format: "images/%05ld.jpg", idx))
            FrameIO.ioQueue.async {
                if let jpg = FrameIO.jpegData(pb) { try? jpg.write(to: url) }
                self.frameQueue.async { self.pendingJPEG -= 1 }
            }
        }

        // Coverage stats every 1.5 s, off the frame queue. The first run waits 1.5 s from the scan's first frame,
        // so a frame delivered from just before the mesh reset can't report the old mesh.
        if lastStats < 0 { lastStats = t }
        if t - lastStats > 1.5 && !statsBusy {
            lastStats = t
            statsBusy = true
            let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
            statsQueue.async {
                let s = MeshExporter.stats(anchors)
                self.frameQueue.async {
                    self.statsBusy = false
                    guard self.scanDir == dir else { return }   // its scan ended (or a new one started) meanwhile
                    self.shadow.floor = s.area(2)
                    self.shadow.walls = s.area(1) + s.area(6) + s.area(7)
                    self.shadow.ceiling = s.area(3)
                    self.shadow.total = s.total
                    self.shadow.hint = self.scanHint()
                }
            }
        }
    }

    private func scanHint() -> String {
        if shadow.total < 3 { return "Walk slowly. Sweep walls, floor and furniture" }
        if shadow.floor < 2 { return "Sweep the floor, especially where the CG will stand" }
        if shadow.walls < 6 { return "Cover every wall, including behind you" }
        if shadow.ceiling < 1.5 { return "Look up: get the ceiling and its lights" }
        return "Looks complete. Fill any holes you can see, then stop"
    }

    // MARK: - Light probes

    private struct Target { var dir: simd_float3; var done: Bool }
    private struct Probe {
        var dir: URL
        var floor: simd_float3
        var center: simd_float3
        var height: Float
        var evs: [Double]
        var targets: [Target]
        var frames: AppendFile
        var captured = 0
        var floorFound = true
    }
    private enum Bracket {
        case idle
        case waiting(target: Int, evIndex: Int, requested: Double, iso: Float, since: Double, matched: Int)
    }
    private var probe: Probe?
    private var finishing = false
    private var bracket: Bracket = .idle
    private var lastFwd = simd_float3(0, 0, -1)
    /// Last arrow shown (frame queue): kept while its target is too close to dead ahead / dead behind to give a direction.
    private var arrowHold: (target: Int, radians: Double)? = nil
    /// The current probe's marker and floor disc in `arView.scene` (main thread).
    private var probeVisuals: [AnchorEntity] = []

    /// Main thread only.
    private func clearProbeVisuals() {
        for a in probeVisuals { arView.scene.removeAnchor(a) }
        probeVisuals = []
    }

    private static func targetDirections() -> [simd_float3] {
        var out: [simd_float3] = []
        // Faster first-pass sweep: 12 views around the horizon and 4 aimed upward.
        // Lower-hemisphere coverage is reduced compared with the original 29-view pattern.
        for i in 0..<12 {
            let az = Float(i) * 30 * .pi / 180
            out.append(simd_float3(sin(az), 0, -cos(az)))
        }
        for i in 0..<4 {
            let az = (Float(i) * 90 + 45) * .pi / 180
            let elevation: Float = 50 * .pi / 180
            out.append(simd_float3(cos(elevation) * sin(az), sin(elevation), -cos(elevation) * cos(az)))
        }
        return out
    }

    /// Start a probe exactly where the phone is now. Its height above the floor is measured by ARKit
    /// (a straight-down raycast onto the floor), not picked from a preset.
    func startProbeHere() {
        guard let frame = arView.session.currentFrame, frame.camera.trackingState == .normal else {
            showToast("Wait for tracking, then try again")
            return
        }
        let t = frame.camera.transform.columns.3
        let center = simd_float3(t.x, t.y, t.z)
        var floor = simd_float3(center.x, center.y - 1.0, center.z)
        var floorFound = false
        let query = ARRaycastQuery(origin: center, direction: simd_float3(0, -1, 0), allowing: .estimatedPlane, alignment: .horizontal)
        if let hit = arView.session.raycast(query).first {
            let p = hit.worldTransform.columns.3
            floor = simd_float3(p.x, p.y, p.z)
            floorFound = true
        }
        let h = center.y - floor.y
        let evList = evs
        let dir = store.newItem(.light)
        let marker = AnchorEntity(world: center)
        marker.addChild(ModelEntity(mesh: .generateSphere(radius: 0.02), materials: [UnlitMaterial(color: .white)]))
        let ring = AnchorEntity(world: floor)
        ring.addChild(ModelEntity(mesh: .generatePlane(width: 0.5, depth: 0.5, cornerRadius: 0.25), materials: [UnlitMaterial(color: UIColor.white.withAlphaComponent(0.25))]))
        clearProbeVisuals()
        arView.scene.addAnchor(marker)
        arView.scene.addAnchor(ring)
        probeVisuals = [marker, ring]
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("images"), withIntermediateDirectories: true)
        frameQueue.async {
            let targets = ARManager.targetDirections().map { Target(dir: $0, done: false) }
            var pr = Probe(dir: dir, floor: floor, center: center, height: h, evs: evList,
                           targets: targets, frames: AppendFile(dir.appendingPathComponent("frames.jsonl")))
            pr.floorFound = floorFound
            self.probe = pr
            self.bracket = .idle
            self.arrowHold = nil
            self.shadow.probeActive = true
            self.shadow.targetsTotal = targets.count
            self.shadow.targetsDone = 0
            self.writeProbeMeta(isFinal: false)
        }
        showToast(floorFound ? String(format: "Probe %.2f m above the floor", h) : "Probe started (floor not found, height unknown)")
    }

    func finishProbe(cancel: Bool = false) {
        frameQueue.async {
            guard let p = self.probe else { return }
            if cancel {
                p.frames.close()
                try? FileManager.default.removeItem(at: p.dir)
            } else {
                self.writeProbeMeta(isFinal: true)
                p.frames.close()
                if p.captured > 0 {
                    let probeFolder = p.dir
                    // This is queued behind all JPEG writes on the serial IO queue.
                    DispatchQueue.main.async { self.probeHDRProcessing = true }
                    FrameIO.ioQueue.async {
                        do {
                            try ProbeHDRIProcessor.generate(in: probeFolder)
                            DispatchQueue.main.async {
                                self.probeHDRProcessing = false
                                self.showToast("Probe saved · HDR ready")
                            }
                        } catch {
                            DispatchQueue.main.async {
                                self.probeHDRProcessing = false
                                self.showToast("Probe saved; HDR merge failed: \(error.localizedDescription)")
                            }
                        }
                    }
                }
            }
            self.probe = nil
            self.finishing = false
            self.bracket = .idle
            self.exposure.unlock()
            self.shadow.probeActive = false
            self.shadow.dots = []
            self.shadow.arrowAngle = nil
            self.arrowHold = nil
            self.shadow.capturing = false
            DispatchQueue.main.async {
                self.clearProbeVisuals()
                self.store.revision += 1
            }
            self.showToast(cancel ? "Probe discarded" : "Saved \(p.dir.lastPathComponent) · \(p.captured) images")
        }
    }

    private func writeProbeMeta(isFinal: Bool) {
        guard let p = probe else { return }
        FrameIO.writeJSON([
            "kind": "light_probe",
            "created": ISO8601DateFormatter().string(from: Date()),
            "complete": isFinal && p.targets.allSatisfy { $0.done },
            "floor_point": FrameIO.array(p.floor),
            "probe_center": FrameIO.array(p.center),
            "height_above_floor": Double(p.height),
            "floor_found": p.floorFound,
            "evs": p.evs,
            "targets": p.targets.map { ["dir": FrameIO.array($0.dir), "done": $0.done] as [String: Any] },
            "images": p.captured,
            "exposure": exposure.meta(),
            "world": worldRef(),
            "notes": "Each target is shot at every EV in `evs` relative to the locked base exposure (ISO and white balance fixed). frames.jsonl records the exposure ARKit actually reported per image.",
        ], to: p.dir.appendingPathComponent("probe.json"))
    }

    private func lightFrame(_ frame: ARFrame) {
        guard var p = probe else { return }
        let cam = frame.camera
        let m = cam.transform
        let pos = simd_float3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let fwd = simd_normalize(-simd_float3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        let steadyDeg = acos(max(-1, min(1, simd_dot(fwd, lastFwd)))) * 180 / .pi
        lastFwd = fwd

        let horiz = simd_length(simd_float2(pos.x - p.center.x, pos.z - p.center.z))
        let dy = pos.y - p.center.y
        // Loose on purpose: images are placed by their own poses (paint onto the scan / triangulate lights),
        // so only direction coverage matters. Staying in the CG's general region keeps the same lights visible.
        let near = horiz < 1.5
        shadow.near = near
        shadow.distance = horiz
        shadow.heightDelta = dy

        func angle(_ d: simd_float3) -> Float { acos(max(-1, min(1, simd_dot(fwd, d)))) * 180 / .pi }

        switch bracket {
        case .idle:
            if near && steadyDeg < 1.5 && pendingJPEG < 4 && cam.trackingState == .normal,
               let i = p.targets.indices.first(where: { !p.targets[$0].done && angle(p.targets[$0].dir) < 6 }) {
                if exposure.locked == nil { exposure.lockCurrent() }
                if let r = exposure.setEV(p.evs[0]) {
                    bracket = .waiting(target: i, evIndex: 0, requested: r.0, iso: r.1, since: frame.timestamp, matched: 0)
                }
            }
        case .waiting(let ti, let ei, let req, let iso, let since, let matched):
            let actual = cam.exposureDuration
            // Within 0.25 EV: the shortest shutters get quantised by the sensor (e.g. 33 us requested, 28 us delivered),
            // which a 12% linear tolerance flagged as a timeout on every -9 EV shot.
            let ok = abs(log2(max(actual, 1e-7) / max(req, 1e-7))) < 0.25
            let timedOut = frame.timestamp - since > 1.2
            if ok && matched < 1 {
                bracket = .waiting(target: ti, evIndex: ei, requested: req, iso: iso, since: since, matched: matched + 1)
            } else if (ok && matched >= 1) || timedOut {
                saveProbeImage(&p, frame: frame, target: ti, ev: p.evs[ei], requested: req, iso: iso, timedOut: !ok)
                if ei + 1 < p.evs.count, let r = exposure.setEV(p.evs[ei + 1]) {
                    bracket = .waiting(target: ti, evIndex: ei + 1, requested: r.0, iso: r.1, since: frame.timestamp, matched: 0)
                } else {
                    exposure.setEV(0)
                    p.targets[ti].done = true
                    bracket = .idle
                    haptic()
                }
            }
        }

        // Overlay: dots are directions around the phone (like a panorama app), so where you stand doesn't matter.
        let vp = viewport
        let vm = cam.viewMatrix(for: .portrait)   // world -> portrait view space (x right, y up, -z forward)
        var dots: [Dot] = []
        var bestAngle: Float = 999
        var best = -1                            // nearest not-done target
        var bestPC = simd_float4(0, 0, -1, 1)    // ...and where it is in portrait view space
        var capturingTarget = -1
        if case .waiting(let ti, _, _, _, _, _) = bracket { capturingTarget = ti }
        for (i, tg) in p.targets.enumerated() {
            let world = pos + tg.dir * 2.0
            let pc = vm * simd_float4(world, 1)
            let state = i == capturingTarget ? 2 : (tg.done ? 1 : 0)
            if pc.z < 0 {
                let pt = cam.projectPoint(world, orientation: .portrait, viewportSize: vp)
                let onScreen = pt.x > 0 && pt.y > 0 && pt.x < vp.width && pt.y < vp.height
                if onScreen {
                    dots.append(Dot(id: i, x: pt.x, y: pt.y, state: state))
                }
            }
            if !tg.done {
                let a = angle(tg.dir)
                if a < bestAngle {
                    bestAngle = a
                    best = i
                    bestPC = pc
                }
            }
        }
        // Arrow: shown whenever a target is left, pointing at the nearest one, on screen or not.
        // Clockwise angle from screen-up (for an arrow.up symbol), from the view-space x/y rather than the projected
        // point: that is the shortest-rotation direction, and it doesn't mirror for targets behind the camera.
        var arrow: Double? = nil
        if best >= 0 {
            // sin of the angle between the view axis and the target: how well x/y define a direction.
            let off = simd_length(simd_float2(bestPC.x, bestPC.y)) / max(simd_length(simd_float3(bestPC.x, bestPC.y, bestPC.z)), 1e-6)
            let a: Double
            if off > (bestPC.z < 0 ? 0.02 : 0.2) {
                a = atan2(Double(bestPC.x), Double(bestPC.y))
            } else if let h = arrowHold, h.target == best {
                // Dead ahead (inside the ring) or nearly dead behind: x/y are too small to give a steady direction
                // and every way round is about as short, so keep the last direction instead of letting it spin.
                a = h.radians
            } else {
                // Nothing to keep: tilt up toward a target above the horizon, down toward one below.
                a = p.targets[best].dir.y >= 0 ? 0 : .pi
            }
            arrowHold = (best, a)
            arrow = a
        } else {
            arrowHold = nil
        }
        shadow.dots = dots
        shadow.arrowAngle = arrow
        shadow.capturing = capturingTarget >= 0
        shadow.targetsDone = p.targets.filter { $0.done }.count
        if !near {
            shadow.lightHint = String(format: "Come back toward the CG spot · %.1f m away", horiz)
        } else if capturingTarget >= 0 {
            shadow.lightHint = "Hold still"
        } else if shadow.targetsDone == p.targets.count {
            shadow.lightHint = "All directions captured. Tap done"
        } else {
            shadow.lightHint = "Aim the ring at each dot. Moving around a little is fine (it helps locate lamps)"
        }
        probe = p
        if shadow.targetsDone == p.targets.count && !shadow.capturing && p.captured > 0 && !finishing {
            finishing = true
            finishProbe()
        }
    }

    private func saveProbeImage(_ p: inout Probe, frame: ARFrame, target: Int, ev: Double, requested: Double, iso: Float, timedOut: Bool) {
        let idx = p.captured
        p.captured += 1
        let name = String(format: "images/t%02ld_ev%+.0f_%04ld.jpg", target, ev, idx)
        var meta = FrameIO.cameraMeta(frame)
        meta["index"] = idx
        meta["target"] = target
        meta["ev"] = ev
        meta["requested_duration"] = requested
        meta["requested_iso"] = Double(iso)
        meta["device_iso"] = Double(exposure.currentISO)
        meta["exposure_timeout"] = timedOut
        meta["global_tone_mapping"] = exposure.locked?.globalToneMapping ?? false
        meta["image"] = name
        p.frames.appendLine(meta)
        let pb = frame.capturedImage
        let url = p.dir.appendingPathComponent(name)
        pendingJPEG += 1
        FrameIO.ioQueue.async {
            if let jpg = FrameIO.jpegData(pb, quality: 0.95) { try? jpg.write(to: url) }
            self.frameQueue.async { self.pendingJPEG -= 1 }
        }
    }

    // MARK: - Record takes

    private var takeDir: URL?
    private var writer: TakeWriter?
    private var takeFrames: AppendFile?
    private var takeDepth: AppendFile?
    private var takeConf: AppendFile?
    private var takeSeg: AppendFile?
    private var takeCount = 0
    private var takeStartT: Double = 0
    private var audio: AVAudioRecorder?
    private var audioStart: Double = 0
    private var depthWH: [Int] = []
    private var segWH: [Int] = []
    private var takeZoom: Double = 1
    private var takeImageWH: [Int] = []

    func toggleRecord() {
        if live.recording { stopRecord() } else { startRecord() }
    }

    private func startRecord() {
        guard !characterPlacementActive else {
            showToast("Tap the ground or cancel character placement first")
            return
        }
        let dir = store.newItem(.takes, label: takeLabel)
        let z = Double(zoom)
        let compositeURL = dir.appendingPathComponent("composite.mov")
        compositeOutputURL = compositeURL
        replayKitRecording = false
        if lockExposureForTakes { frameQueue.async { self.exposure.lockCurrent() } }
        // Audio goes to its own file (synced by host-clock timestamps in meta.json).
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.record, mode: .default)
            try s.setActive(true)
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                                           AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
            let rec = try AVAudioRecorder(url: dir.appendingPathComponent("audio.m4a"), settings: settings)
            rec.record()
            audio = rec
            audioStart = CACurrentMediaTime()
        } catch {
            audio = nil
        }
        live.recording = true
        let screenRecorder = RPScreenRecorder.shared()
        if screenRecorder.isAvailable {
            screenRecorder.isMicrophoneEnabled = false
            screenRecorder.startRecording { error in
                if let error {
                    self.showToast("Composite capture unavailable: \(error.localizedDescription)")
                } else {
                    if self.live.recording {
                        self.replayKitRecording = true
                    } else {
                        screenRecorder.stopRecording(withOutput: compositeURL) { stopError in
                            if let stopError { self.showToast("Composite save failed: \(stopError.localizedDescription)") }
                        }
                    }
                }
            }
        } else {
            showToast("Screen capture unavailable; camera take will still record")
        }
        frameQueue.async {
            self.takeDir = dir
            self.writer = nil
            self.takeFrames = AppendFile(dir.appendingPathComponent("frames.jsonl"))
            self.takeDepth = AppendFile(dir.appendingPathComponent("depth.u16"))
            self.takeConf = AppendFile(dir.appendingPathComponent("depth_conf.u8"))
            self.takeSeg = AppendFile(dir.appendingPathComponent("person_mask.u8"))
            self.takeCount = 0
            self.depthWH = []
            self.segWH = []
            self.takeZoom = z
            self.takeImageWH = []
            self.shadow.recording = true
            self.shadow.recFrames = 0
            self.shadow.recDropped = 0
            self.shadow.recSeconds = 0
        }
    }

    private func stopRecord() {
        live.recording = false
        let label = takeLabel
        let lockFlag = lockExposureForTakes
        audio?.stop()
        let audioOK = audio != nil
        audio = nil
        let aStart = audioStart
        let hadComposite = replayKitRecording
        replayKitRecording = false
        let compositeURL = compositeOutputURL
        compositeOutputURL = nil
        let screenGroup = DispatchGroup()
        if hadComposite, let compositeURL {
            screenGroup.enter()
            RPScreenRecorder.shared().stopRecording(withOutput: compositeURL) { error in
                if let error {
                    try? FileManager.default.removeItem(at: compositeURL)
                    self.showToast("Composite save failed: \(error.localizedDescription)")
                }
                screenGroup.leave()
            }
        }
        frameQueue.async {
            self.shadow.recording = false
            guard let dir = self.takeDir else { return }
            self.takeFrames?.close(); self.takeDepth?.close(); self.takeConf?.close(); self.takeSeg?.close()
            let w = self.writer
            let frames = self.takeCount
            let first = w?.firstTime ?? 0
            let dropped = w?.dropped ?? 0
            let meta: [String: Any] = [
                "kind": "take",
                "created": ISO8601DateFormatter().string(from: Date()),
                "label": label,
                "frames": frames,
                "dropped_video_frames": dropped,
                "first_frame_t": first,
                "audio": opt(audioOK ? "audio.m4a" : nil),
                "audio_start_t": opt(audioOK ? aStart : nil),
                "audio_offset_s": opt(audioOK ? aStart - first : nil),
                "video": "video.mov (HEVC, sensor orientation; track has a 90 deg display rotation)",
                "composite_video": hadComposite ? "composite.mov (ReplayKit screen capture with AR overlay and app UI)" : NSNull(),
                "depth": ["file": "depth.u16", "wh": self.depthWH, "unit": "mm", "note": "one frame per frames.jsonl line with depth_index"] as [String: Any],
                "depth_confidence": ["file": "depth_conf.u8", "wh": self.depthWH] as [String: Any],
                "person_mask": ["file": "person_mask.u8", "wh": self.segWH] as [String: Any],
                "exposure": self.exposure.meta(),
                "world": self.worldRef(),
                "zoom": self.zoomMeta(),
            ]
            if lockFlag { self.exposure.unlock() }
            self.takeDir = nil
            self.writer = nil
            let finish = {
                FrameIO.writeJSON(meta, to: dir.appendingPathComponent("meta.json"))
                DispatchQueue.main.async { self.store.revision += 1 }
                let compositeNote = hadComposite ? " · composite saved" : " · no composite"
                self.showToast("Saved \(dir.lastPathComponent) · \(frames) camera frames\(compositeNote)")
            }
            if let w { w.finish { screenGroup.notify(queue: self.frameQueue, execute: finish) } }
            else { screenGroup.notify(queue: self.frameQueue, execute: finish) }
        }
    }

    /// meta.json "zoom": the factor plus the crop it means for a 9:16 delivery, in upright (portrait) pixels.
    /// Same rule as the pipeline (extract_plate.py / arcap_common.cover_fit): cover-fit the upright frame into
    /// 9:16, then scale by `factor` about the centre.
    private func zoomMeta() -> [String: Any] {
        var d: [String: Any] = [
            "factor": takeZoom,
            "output_aspect": "9:16",
            "note": "video.mov and the intrinsics are always the full sensor frame. The viewfinder showed the centred 9:16 cover-fit crop of the upright frame, scaled by factor; crop the same way in post.",
        ]
        if takeImageWH.count == 2 {
            let wr = Double(takeImageWH[1]), hr = Double(takeImageWH[0])   // upright = sensor rotated 90 deg
            var cw = wr, ch = hr
            if wr / hr > 9.0 / 16.0 { cw = hr * 9.0 / 16.0 } else { ch = wr * 16.0 / 9.0 }
            cw /= takeZoom; ch /= takeZoom
            let r = { (v: Double) in (v * 10).rounded() / 10 }
            d["crop_upright_px"] = [r((wr - cw) / 2), r((hr - ch) / 2), r(cw), r(ch)]
            d["lossless_up_to"] = r(1 / max(1080 / wr, 1920 / hr) * 100) / 100
        }
        return d
    }

    private func recordFrame(_ frame: ARFrame) {
        guard shadow.recording, let dir = takeDir else { return }
        let pb = frame.capturedImage
        if writer == nil {
            writer = try? TakeWriter(url: dir.appendingPathComponent("video.mov"),
                                     width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
            takeStartT = frame.timestamp
            takeImageWH = [CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)]
        }
        guard let w = writer else { return }
        let wrote = w.append(pb, time: frame.timestamp)
        var meta = FrameIO.cameraMeta(frame)
        if wrote { meta["video_frame"] = takeCount } else { meta["video_frame"] = NSNull() }
        if let d = frame.sceneDepth {
            let (data, dw, dh) = FrameIO.depthMillimetres(d.depthMap)
            takeDepth?.append(data)
            depthWH = [dw, dh]
            if let c = d.confidenceMap { takeConf?.append(FrameIO.bytes8(c).0) }
            meta["depth_index"] = takeCount
        }
        if let seg = frame.segmentationBuffer {
            let (sd, sw, sh) = FrameIO.bytes8(seg)
            takeSeg?.append(sd)
            segWH = [sw, sh]
            meta["mask_index"] = takeCount
        }
        meta["index"] = takeCount
        takeFrames?.appendLine(meta)
        takeCount += 1
        shadow.recFrames = w.written
        shadow.recDropped = w.dropped
        shadow.recSeconds = frame.timestamp - takeStartT
    }

}
