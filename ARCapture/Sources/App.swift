import SwiftUI
import RealityKit

@main
struct ARCaptureApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
        }
    }
}

struct ARViewContainer: UIViewRepresentable {
    let arView: ARView
    func makeUIView(context: Context) -> ARView { arView }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

struct RootView: View {
    @ObservedObject var ar = ARManager.shared
    @ObservedObject var store = ProjectStore.shared
    @State private var tab: Mode = .scan
    @State private var showFolders = false

    private var busy: Bool { ar.live.scanning || ar.live.probeActive || ar.live.recording }

    var body: some View {
        ZStack {
            GeometryReader { g in
                ARViewContainer(arView: ar.arView)
                    .onAppear { ar.setViewport(g.size) }
                    .onChange(of: g.size) { _, s in ar.setViewport(s) }
            }
            .ignoresSafeArea()

            if tab == .light { LightOverlay(live: ar.live).ignoresSafeArea() }

            VStack(spacing: 12) {
                TopBar(showFolders: $showFolders, tab: tab, busy: busy)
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
                    }
                }
                TabBar(tab: $tab, disabled: busy)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .animation(.easeOut(duration: 0.2), value: ar.toast)
        }
        .onAppear { ar.start() }
        .onChange(of: tab) { _, m in ar.setMode(m) }
        .sheet(isPresented: $showFolders) { FoldersSheet() }
    }
}

// MARK: - chrome

struct TopBar: View {
    @ObservedObject var ar = ARManager.shared
    @ObservedObject var store = ProjectStore.shared
    @Binding var showFolders: Bool
    let tab: Mode
    let busy: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button { showFolders = true } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill").font(.system(size: 12))
                    Text(store.active).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).opacity(0.6)
                }
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .disabled(busy)
            Spacer()
            if tab != .scan && ar.canAlign && ar.live.aligned == nil && !busy {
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
    @Binding var tab: Mode
    let disabled: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Mode.allCases, id: \.self) { m in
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
    private let heights: [(String, Float)] = [("Floor 0.3 m", 0.3), ("Table 0.9 m", 0.9), ("Eye 1.5 m", 1.5)]
    var body: some View {
        let l = ar.live
        VStack(spacing: 12) {
            if l.probeActive {
                HStack(spacing: 6) {
                    Chip(text: "\(l.targetsDone) / \(l.targetsTotal)")
                    Chip(text: ar.evs.map { $0 == 0 ? "0" : String(format: "%.0f", $0) }.joined(separator: " · ") + " EV")
                    Chip(text: l.near ? "On spot" : "Off spot", ok: l.near)
                }
                Hint(text: l.lightHint)
                HStack(spacing: 12) {
                    Button("Discard") { ar.finishProbe(cancel: true) }
                        .buttonStyle(PillButton(fill: Color.white.opacity(0.15)))
                    Button("Done") { ar.finishProbe() }
                        .buttonStyle(PillButton(fill: .white, text: .black))
                }
            } else {
                Picker("Height", selection: $ar.probeHeight) {
                    ForEach(0..<heights.count, id: \.self) { i in Text(heights[i].0).tag(heights[i].1) }
                }
                .pickerStyle(.segmented)
                Picker("Brackets", selection: $ar.evs) {
                    Text("0 / −3 / −6 EV").tag([0.0, -3.0, -6.0])
                    Text("0 / −3 / −6 / −9 EV").tag([0.0, -3.0, -6.0, -9.0])
                }
                .pickerStyle(.segmented)
                Hint(text: "Aim the crosshair at the floor where the CG goes. You can capture as many probes as you like in this folder.")
                Button("Set spot") { ar.setProbeSpot() }
                    .buttonStyle(PillButton(fill: .white, text: .black))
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
                } else {
                    Image(systemName: "plus").font(.system(size: 28, weight: .light))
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
        VStack(spacing: 12) {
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
            HStack(spacing: 6) {
                Chip(text: l.formatText)
                Chip(text: "Depth", ok: l.depthOK)
                if l.recording {
                    Chip(text: "\(l.recFrames) f")
                    if l.recDropped > 0 { Chip(text: "\(l.recDropped) dropped") }
                }
            }
            ShutterButton(active: l.recording, color: .red) { ar.toggleRecord() }
        }
        .foregroundStyle(.white)
    }
}

// MARK: - Folders

struct FoldersSheet: View {
    @ObservedObject var store = ProjectStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showNew = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Folders") {
                    ForEach(store.projects, id: \.self) { name in
                        Button {
                            store.select(name)
                        } label: {
                            HStack {
                                Image(systemName: name == store.active ? "folder.fill" : "folder")
                                Text(name)
                                Spacer()
                                Text("\(store.count(.scans, in: name)) scan · \(store.count(.light, in: name)) light · \(store.count(.takes, in: name)) takes")
                                    .font(.caption).foregroundStyle(.secondary)
                                if name == store.active { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                    .onDelete { idx in
                        let names = idx.map { store.projects[$0] }
                        for n in names { store.delete(n) }
                    }
                }
                ForEach(ProjectStore.Kind.allCases, id: \.self) { kind in
                    let items = store.items(kind)
                    Section("\(kind.title) in \(store.active)") {
                        if items.isEmpty {
                            Text("None yet").foregroundStyle(.secondary)
                        }
                        ForEach(items, id: \.self) { url in
                            HStack {
                                Text(url.lastPathComponent).font(.system(.body, design: .monospaced))
                                Spacer()
                                Text(store.sizeString(url)).font(.caption).foregroundStyle(.secondary)
                                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                                    .buttonStyle(.borderless)
                            }
                        }
                        .onDelete { idx in
                            for i in idx { store.deleteItem(items[i]) }
                        }
                    }
                }
                Section {
                    Text("Files are also in the Files app (On My iPhone › ARCapture) and in Finder when the phone is plugged into a Mac.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .id(store.revision)
            .navigationTitle("Folders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showNew = true } label: { Image(systemName: "folder.badge.plus") }
                }
            }
            .alert("New folder", isPresented: $showNew) {
                TextField("e.g. kitchen", text: $newName)
                Button("Create") { store.create(newName); newName = "" }
                Button("Cancel", role: .cancel) { newName = "" }
            }
        }
    }
}
