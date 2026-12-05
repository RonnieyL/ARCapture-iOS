import SwiftUI
import RealityKit

@main
struct ARCaptureApp: App {
    var body: some SwiftUI.Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
        }
    }
}

/// Hosts the shared ARView. With `imageAspect` set (Record), the ARView takes the camera image's aspect, is
/// cover-fitted into the host and scaled by `zoom` about the centre, and the host clips: the viewfinder then shows
/// exactly the crop the pipeline makes (arcap_common.cover_fit with zoom). Otherwise the ARView fills the host.
struct ARViewContainer: UIViewRepresentable {
    let arView: ARView
    var zoom: CGFloat = 1
    var imageAspect: CGFloat? = nil
    func makeUIView(context: Context) -> ARHostView { ARHostView(arView: arView) }
    func updateUIView(_ v: ARHostView, context: Context) {
        let jump = abs(v.zoom - zoom) > 0.2   // preset taps animate; pinches track the fingers
        v.imageAspect = imageAspect
        v.zoom = zoom
        if jump { UIView.animate(withDuration: 0.18) { v.layoutIfNeeded() } }
    }
}

final class ARHostView: UIView {
    let arView: ARView
    var zoom: CGFloat = 1 { didSet { if zoom != oldValue { setNeedsLayout() } } }
    var imageAspect: CGFloat? = nil { didSet { if imageAspect != oldValue { setNeedsLayout() } } }

    init(arView: ARView) {
        self.arView = arView
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = .black
        addSubview(arView)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        var size = bounds.size
        if let a = imageAspect, a > 0, size.width > 0, size.height > 0 {
            size = size.width / size.height > a ? CGSize(width: size.width, height: size.width / a)
                                                : CGSize(width: size.height * a, height: size.height)
        }
        // bounds and center ignore the transform, so set them directly (no reset to identity, which would make an
        // animated preset tap start from 1x). The transform only magnifies the rendered layer, so the drawable
        // stays screen-sized while zoomed.
        let b = CGRect(origin: .zero, size: size)
        if arView.bounds != b { arView.bounds = b }
        arView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        arView.transform = CGAffineTransform(scaleX: zoom, y: zoom)
    }
}

/// The 9:16 delivery frame, as large as fits in `s`, centred.
func deliveryBox(in s: CGSize) -> CGSize {
    s.width / max(s.height, 1) < 9.0 / 16.0 ? CGSize(width: s.width, height: s.width * 16 / 9)
                                             : CGSize(width: s.height * 9 / 16, height: s.height)
}

/// Bottom-bar tabs. UI only: scan/light/record map to an AR `Mode`; Files has none, so the AR session keeps its last mode.
enum AppTab: CaseIterable, Hashable {
    case scan, light, record, files
    var mode: Mode? {
        switch self {
        case .scan: return .scan
        case .light: return .light
        case .record: return .record
        case .files: return nil
        }
    }
    var title: String { mode?.title ?? "Files" }
    var icon: String { mode?.icon ?? "folder" }
}

struct RootView: View {
    @ObservedObject var ar = ARManager.shared
    @State private var tab: AppTab = .scan
    @State private var pinchBase: CGFloat? = nil

    private var busy: Bool { ar.live.scanning || ar.live.probeActive || ar.live.recording }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { g in
                // Record shows the 9:16 delivery frame at the take's zoom; Scan and Light stay full screen.
                let rec = tab == .record
                let box = rec ? deliveryBox(in: g.size) : g.size
                ARViewContainer(arView: ar.arView, zoom: rec ? ar.zoom : 1, imageAspect: rec ? ar.live.portraitAspect : nil)
                    .frame(width: box.width, height: box.height)
                    .overlay { Rectangle().stroke(Color.white.opacity(rec ? 0.35 : 0), lineWidth: 1) }
                    .overlay {
                        if rec && ar.characterPlacementActive && !ar.live.recording {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(
                                    SpatialTapGesture().onEnded { value in
                                        ar.placeCharacter(at: value.location)
                                    }
                                )
                        }
                    }
                    .position(x: g.size.width / 2, y: g.size.height / 2)
                    .onAppear { ar.setViewport(g.size) }
                    .onChange(of: g.size) { _, s in ar.setViewport(s) }
            }
            .ignoresSafeArea()

            if tab == .record && !ar.live.recording && !ar.characterPlacementActive {
                // Pinch anywhere on the viewfinder; the controls above stay tappable.
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .gesture(
                        MagnifyGesture()
                            .onChanged { v in
                                if pinchBase == nil { pinchBase = ar.zoom }
                                ar.setZoom((pinchBase ?? 1) * v.magnification)
                            }
                            .onEnded { _ in pinchBase = nil }
                    )
            }

            if tab == .light { LightOverlay(live: ar.live).ignoresSafeArea() }
            if tab == .files { Color.black.ignoresSafeArea() }

            VStack(spacing: 12) {
                if tab == .files {
                    FilesView()
                } else {
                    VStack(spacing: 12) {
                        TopBar(tab: $tab, busy: busy)
                        if let t = ar.toast {
                            Text(t)
                                .font(.system(size: 13, weight: .medium, design: .rounded))
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                                .transition(.opacity)
                        }
                        Spacer()
                        Group {
                            switch tab {
                            case .scan: ScanPanel()
                            case .light: LightPanel()
                            case .record: RecordPanel()
                            case .files: EmptyView()
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }
                TabBar(tab: $tab, disabled: busy)
                    .padding(.horizontal, 16)
            }
            .padding(.bottom, 6)
            .animation(.easeOut(duration: 0.2), value: ar.toast)
        }
        .onAppear { ar.start() }
        .onChange(of: tab) { _, t in
            if let m = t.mode { ar.setMode(m) }
        }
    }
}

// MARK: - chrome

struct TopBar: View {
    @ObservedObject var ar = ARManager.shared
    @ObservedObject var store = ProjectStore.shared
    @Binding var tab: AppTab
    let busy: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button { tab = .files } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill").font(.system(size: 12))
                    Text(store.activeTitle).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).opacity(0.6)
                }
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .disabled(busy)
            Spacer()
            if (tab == .light || tab == .record) && ar.canAlign && (ar.live.aligned == nil || !ar.live.trackingOK) && !busy {
                Button { ar.relocalize() } label: {
                    Label(ar.live.relocalizing ? "Aligning" : "Align", systemImage: "scope")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            }
            HStack(spacing: 6) {
                Circle().fill(ar.live.trackingOK ? Color.green : Color.orange).frame(width: 7, height: 7)
                Text(ar.live.aligned.map { "\(ar.live.tracking) · \($0)" } ?? ar.live.tracking).lineLimit(1)
            }
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .foregroundStyle(.white)
    }
}

struct TabBar: View {
    @Binding var tab: AppTab
    let disabled: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(AppTab.allCases, id: \.self) { m in
                Button { tab = m } label: {
                    VStack(spacing: 3) {
                        Image(systemName: m.icon).font(.system(size: 17, weight: .medium))
                        Text(m.title).font(.system(size: 11, weight: .semibold, design: .rounded))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                    .foregroundStyle(tab == m ? Color.black : Color.white.opacity(0.75))
                    .background(tab == m ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(disabled && tab != m)
            }
        }
        .padding(4)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .opacity(disabled ? 0.55 : 1)
    }
}

struct Chip: View {
    let text: String
    var ok: Bool? = nil
    var body: some View {
        HStack(spacing: 4) {
            if let ok = ok {
                Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? Color.green : Color.white.opacity(0.5))
            }
            Text(text)
        }
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

struct ShutterButton: View {
    let active: Bool
    var color: Color = .white
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 74, height: 74)
                RoundedRectangle(cornerRadius: active ? 8 : 30, style: .continuous)
                    .fill(color)
                    .frame(width: active ? 30 : 60, height: active ? 30 : 60)
            }
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: active)
        }
    }
}

struct Hint: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 14, weight: .medium, design: .rounded))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Scan

struct ScanPanel: View {
    @ObservedObject var ar = ARManager.shared
    var body: some View {
        let l = ar.live
        VStack(spacing: 12) {
            if l.scanning {
                HStack(spacing: 6) {
                    Chip(text: "Floor", ok: l.floor >= 2)
                    Chip(text: "Walls", ok: l.walls >= 6)
                    Chip(text: "Ceiling", ok: l.ceiling >= 1.5)
                    Chip(text: String(format: "%.0f m\u{00B2}", l.total))
                }
                Hint(text: l.hint)
                Text("\(l.keyframes) keyframes").font(.system(size: 11, design: .rounded)).foregroundStyle(.white.opacity(0.7))
            } else {
                Hint(text: "Scan the room once per location. The mesh, keyframes and a map for aligning later takes are saved to this folder.")
            }
            ShutterButton(active: l.scanning) { ar.toggleScan() }
        }
        .foregroundStyle(.white)
    }
}

// MARK: - Light

struct LightPanel: View {
    @ObservedObject var ar = ARManager.shared
    var body: some View {
        let l = ar.live
        VStack(spacing: 12) {
            if l.probeActive {
                HStack(spacing: 6) {
                    Chip(text: "\(l.targetsDone) / \(l.targetsTotal)")
                    Chip(text: ar.evs.map { $0 == 0 ? "0" : String(format: "%.0f", $0) }.joined(separator: " · ") + " EV")
                    Chip(text: l.near ? "In region" : "Too far", ok: l.near)
                }
                Hint(text: l.lightHint)
                HStack(spacing: 12) {
                    Button("Discard") { ar.finishProbe(cancel: true) }
                        .buttonStyle(PillButton(fill: Color.white.opacity(0.15)))
                    Button("Done") { ar.finishProbe() }
                        .buttonStyle(PillButton(fill: .white, text: .black))
                }
            } else {
                if ar.probeHDRProcessing {
                    HStack(spacing: 10) {
                        ProgressView().tint(.white)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Building probe HDR…").font(.system(size: 14, weight: .semibold, design: .rounded))
                            Text("Merging exposures and aligning the panorama")
                                .font(.system(size: 11, weight: .medium, design: .rounded)).opacity(0.8)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    Picker("Brackets", selection: $ar.evs) {
                        Text("0 / −3 / −6 EV").tag([0.0, -3.0, -6.0])
                        Text("0 / −3 / −6 / −9 EV").tag([0.0, -3.0, -6.0, -9.0])
                    }
                    .pickerStyle(.segmented)
                    Hint(text: "Stand where the CG goes and hold the phone where its body will be (a dog \u{2248} knee height, a person \u{2248} chest). Height is measured automatically. Capture as many probes as you like.")
                    Button("Start probe here") { ar.startProbeHere() }
                        .buttonStyle(PillButton(fill: .white, text: .black))
                }
            }
        }
        .foregroundStyle(.white)
    }
}

struct LightOverlay: View {
    let live: LiveState
    var body: some View {
        GeometryReader { g in
            ZStack {
                ForEach(live.dots) { d in
                    Circle()
                        .fill(d.state == 1 ? Color.green : (d.state == 2 ? Color.yellow : Color.clear))
                        .overlay(Circle().stroke(Color.white, lineWidth: d.state == 0 ? 2 : 0))
                        .frame(width: d.state == 2 ? 22 : (d.state == 1 ? 10 : 18), height: d.state == 2 ? 22 : (d.state == 1 ? 10 : 18))
                        .position(x: d.x, y: d.y)
                }
                // aim ring / crosshair at the centre of the screen
                if live.probeActive {
                    Circle().stroke(live.capturing ? Color.yellow : Color.white, lineWidth: 2)
                        .frame(width: 44, height: 44)
                        .position(x: g.size.width / 2, y: g.size.height / 2)
                }
                if let a = live.arrowAngle {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 34))
                        .rotationEffect(.radians(a))
                        .offset(x: CGFloat(sin(a)) * 90, y: CGFloat(-cos(a)) * 90)
                        .position(x: g.size.width / 2, y: g.size.height / 2)
                }
            }
            .foregroundStyle(.white)
        }
        .allowsHitTesting(false)
    }
}

struct PillButton: ButtonStyle {
    var fill: Color
    var text: Color = .white
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundStyle(text)
            .padding(.horizontal, 26).padding(.vertical, 12)
            .background(fill, in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: - Record

struct RecordPanel: View {
    @ObservedObject var ar = ARManager.shared
    var body: some View {
        let l = ar.live
        VStack(spacing: 7) {
            if ar.characterPlacementActive && !l.recording {
                HStack(spacing: 10) {
                    Label("Tap the ground to place the bear", systemImage: "hand.tap")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                    Spacer(minLength: 4)
                    Button("Cancel") { ar.beginCharacterPlacement() }
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.black.opacity(0.35), in: Capsule())
            } else {
            if ar.probeHDRProcessing {
                HStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text("Preparing probe lighting…")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
            }
            if l.recording {
                Text(String(format: "%02ld:%04.1f", Int(l.recSeconds) / 60, l.recSeconds.truncatingRemainder(dividingBy: 60)))
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Color.red.opacity(0.85), in: Capsule())
            } else {
                HStack(spacing: 8) {
                    TextField("Label, e.g. kitchen-S03", text: $ar.takeLabel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                    Toggle(isOn: $ar.lockExposureForTakes) { Text("AE lock").font(.system(size: 12, weight: .semibold, design: .rounded)) }
                        .toggleStyle(.button)
                        .tint(.white)
                }
            }
            if !l.recording { ZoomPresets() }
            if !l.recording {
                Button { ar.applyLatestProbeLighting() } label: {
                    Label(ar.probeHDRProcessing ? "Preparing…" : (ar.probeLightingActive ? "Refresh probe lighting" : "Use latest probe HDR"), systemImage: "light.beacon.max")
                }
                .buttonStyle(PillButton(fill: ar.probeLightingActive ? Color.yellow.opacity(0.28) : Color.white.opacity(0.16)))
                .disabled(ar.probeHDRProcessing)
                HStack(spacing: 8) {
                    Button { ar.beginCharacterPlacement() } label: {
                        Label(
                            ar.characterPlacementActive ? "Cancel placement" : (ar.characterPlaced ? "Move character" : "Place character"),
                            systemImage: ar.characterPlacementActive ? "xmark" : "figure.stand"
                        )
                    }
                    .buttonStyle(PillButton(
                        fill: ar.characterPlacementActive ? Color.yellow : Color.white.opacity(0.16),
                        text: ar.characterPlacementActive ? .black : .white
                    ))

                    if ar.characterPlaced {
                        Button { ar.removeCharacter() } label: {
                            Label("Remove", systemImage: "trash")
                        }
                        .buttonStyle(PillButton(fill: Color.white.opacity(0.16)))
                    }
                }
                if ar.characterPlacementActive {
                    Hint(text: "Tap the live view where the character’s feet should touch the ground")
                } else if ar.characterPlaced {
                    Text("Character is anchored in the live scene")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            HStack(spacing: 6) {
                Chip(text: l.formatText)
                Chip(text: "Depth", ok: l.depthOK)
                if l.recording {
                    if ar.zoom > 1.01 { Chip(text: zoomText(ar.zoom)) }
                    Chip(text: "\(l.recFrames) f")
                    if l.recDropped > 0 { Chip(text: "\(l.recDropped) dropped") }
                }
                if ar.zoom > l.losslessZoom + 0.01 { Chip(text: "Softer than 1080p") }
            }
            ShutterButton(active: l.recording, color: .red) { ar.toggleRecord() }
            }
        }
        .foregroundStyle(.white)
    }
}

func zoomText(_ z: CGFloat) -> String {
    abs(z - z.rounded()) < 0.05 ? "\(Int(z.rounded()))\u{00D7}" : String(format: "%.1f\u{00D7}", z)
}

/// Zoom buttons for Record (pinch for anything in between). Digital: the crop is applied in post.
struct ZoomPresets: View {
    @ObservedObject var ar = ARManager.shared
    var body: some View {
        let onPreset = ARManager.zoomPresets.contains { abs($0 - ar.zoom) < 0.05 }
        HStack(spacing: 6) {
            ForEach(ARManager.zoomPresets, id: \.self) { z in
                let on = abs(z - ar.zoom) < 0.05
                Button { ar.setZoom(z) } label: {
                    Text(zoomText(z))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .frame(minWidth: 44, minHeight: 30)
                        .foregroundStyle(on ? Color.black : Color.white)
                        .background(on ? Color.yellow : Color.white.opacity(0.15), in: Capsule())
                }
            }
            if !onPreset {
                Text(zoomText(ar.zoom))
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .frame(minWidth: 44, minHeight: 30)
                    .foregroundStyle(Color.black)
                    .background(Color.yellow, in: Capsule())
            }
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Capsule())
    }
}
