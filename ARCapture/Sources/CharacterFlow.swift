import SwiftUI

/// The Character tab: one guided pass in a fresh folder. Scan the room, take a light probe where the character
/// will stand, then place the character and light it from that probe (lights placed in the scanned room,
/// shadows on the real floor, floor reflection).
final class CharacterFlow: ObservableObject {
    static let shared = CharacterFlow()

    enum Step: Int, Comparable {
        case start, scan, probe, align, place, done
        static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
    }

    @Published private(set) var step: Step = .start
    @Published private(set) var folder: String? = nil

    /// AR mode for the current step.
    var mode: Mode {
        switch step {
        case .start, .scan: return .scan
        case .probe: return .light
        case .align, .place, .done: return .record
        }
    }

    private var ar: ARManager { ARManager.shared }

    func begin() {
        let f = DateFormatter()
        f.dateFormat = "MMM d HH.mm"
        folder = ProjectStore.shared.create("character \(f.string(from: Date()))")
        step = .scan
        ar.setMode(.scan)
        if !ar.live.scanning { ar.toggleScan() }
    }

    func finishScan() {
        if ar.live.scanning { ar.toggleScan() }   // ARManager publishes lastSavedScan when it's written
    }

    func scanSaved() {
        guard step == .scan else { return }
        step = .probe
        ar.setMode(.light)
    }

    func probeFinished() {
        guard step == .probe else { return }
        step = .place
        ar.setMode(.record)
        ar.beginCharacterPlacement()
    }

    func characterPlaced() {
        guard step == .place else { return }
        step = .done
        ar.applyLatestProbeLighting()
        if CharacterFlow.autoDemo { cycleViews(0) }
    }

    /// Development aid: cycles the character between an open spot and spots behind real things, in the final and
    /// LiDAR depth views, so occlusion can be checked without touching the phone.
    private func cycleViews(_ i: Int) {
        let plan: [(view: Int, seconds: Double, spot: CGPoint)] = [
            (0, 7, CGPoint(x: 0.5, y: 0.66)), (3, 5, CGPoint(x: 0.5, y: 0.66)),
            (0, 9, CGPoint(x: 0.47, y: 0.40)), (3, 5, CGPoint(x: 0.47, y: 0.40)),
            (0, 9, CGPoint(x: 0.25, y: 0.41)), (2, 4, CGPoint(x: 0.25, y: 0.41)),
        ]
        let s = plan[i % plan.count]
        ar.debugView = s.view
        ar.placeCharacter(atFraction: s.spot)
        DispatchQueue.main.asyncAfter(deadline: .now() + s.seconds) {
            guard self.step == .done else { self.ar.debugView = 0; return }
            self.cycleViews(i + 1)
        }
    }

    func restart() {
        step = .start
        folder = nil
        ar.setMode(.scan)
    }

    // MARK: Reuse an earlier scan + probe (same room, same lighting)

    /// The active folder if it has a scan with a saved map and a probe, else the newest "character…" folder that does.
    func reusableFolder() -> String? {
        let store = ProjectStore.shared
        let fm = FileManager.default
        func ok(_ path: String) -> Bool {
            let hasMap = store.items(.scans, in: path).contains { fm.fileExists(atPath: $0.appendingPathComponent("worldmap.arexperience").path) }
            let hasProbe = store.items(.light, in: path).contains { fm.fileExists(atPath: $0.appendingPathComponent("frames.jsonl").path) }
            return hasMap && hasProbe
        }
        if ok(store.active) { return store.active }
        func modified(_ path: String) -> Date {
            (try? store.url(path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return store.subfolders("")
            .filter { store.folderName($0).hasPrefix("character") && ok($0) }
            .max { modified($0) < modified($1) }
    }

    /// Re-align to that folder's scan (a new app session has a new world frame), then go straight to placement.
    func reuse(_ path: String) {
        ProjectStore.shared.select(path)
        folder = path
        step = .align
        ar.setMode(.record)
        ar.relocalize()
    }

    func aligned() {
        guard step == .align else { return }
        step = .place
        ar.beginCharacterPlacement()
        if autoPending {
            autoPending = false
            autoPlace(attempt: 0)
        }
    }

    // MARK: Development aid

    /// When true, launching the app reuses the latest character folder, places the character in the middle of
    /// the view and lights it, with no taps (for testing with the phone propped up). Off for normal use.
    static let autoDemo = false
    private var autoPending = false

    func runAutoDemo() {
        guard CharacterFlow.autoDemo, step == .start, let r = reusableFolder() else { return }
        autoPending = true
        reuse(r)
        // A propped-up phone can't line up with the scan (that needs some movement). After a while, carry on in
        // a fresh world frame so the rendering can still be checked; the probe's lights are then not lined up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
            guard self.step == .align else { return }
            self.ar.skipAlignment()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.aligned() }
        }
    }

    /// Keeps trying the floor in the lower middle of the view until a placement lands (the phone may be moving).
    private func autoPlace(attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard self.step == .place, !self.ar.characterPlaced, attempt < 30 else { return }
            if !self.ar.characterPlacementActive { self.ar.beginCharacterPlacement() }
            self.ar.placeCharacterAtCenter()
            self.autoPlace(attempt: attempt + 1)
        }
    }
}

struct CharacterPanel: View {
    @ObservedObject var ar = ARManager.shared
    @ObservedObject var flow = CharacterFlow.shared
    @State private var reusable: String? = nil

    var body: some View {
        let l = ar.live
        VStack(spacing: 12) {
            if flow.step < .place { StepsRow(step: flow.step) }
            switch flow.step {
            case .start:
                Hint(text: "New folder, then: scan the room, take a light probe where the character will stand, place it.")
                if let r = reusable {
                    Button("Reuse \(ProjectStore.shared.folderName(r))") { flow.reuse(r) }
                        .buttonStyle(PillButton(fill: .white, text: .black))
                    Button("Start fresh") { flow.begin() }
                        .buttonStyle(PillButton(fill: Color.white.opacity(0.16)))
                } else {
                    Button("Start") { flow.begin() }
                        .buttonStyle(PillButton(fill: .white, text: .black))
                }

            case .scan:
                if l.scanning {
                    HStack(spacing: 6) {
                        Chip(text: "Floor", ok: l.floor >= 2)
                        Chip(text: "Walls", ok: l.walls >= 6)
                        Chip(text: "Ceiling", ok: l.ceiling >= 1.5)
                    }
                    Hint(text: l.hint)
                    Button("Done scanning") { flow.finishScan() }
                        .buttonStyle(PillButton(fill: .white, text: .black))
                } else {
                    Busy(text: "Saving scan…")
                }

            case .probe:
                if ar.probeHDRProcessing {
                    Busy(text: "Building probe HDR…")
                } else if l.probeActive {
                    Chip(text: "\(l.targetsDone) / \(l.targetsTotal)", ok: l.near)
                    Hint(text: l.lightHint)
                    HStack(spacing: 12) {
                        Button("Cancel") { ar.finishProbe(cancel: true) }
                            .buttonStyle(PillButton(fill: Color.white.opacity(0.16)))
                        Button("Done") { ar.finishProbe() }
                            .buttonStyle(PillButton(fill: .white, text: .black))
                    }
                } else {
                    Hint(text: "Stand where the character will stand, phone at its body height, then aim at each dot.")
                    Button("Start probe here") { ar.startProbeHere() }
                        .buttonStyle(PillButton(fill: .white, text: .black))
                }

            case .align:
                Busy(text: "Look around the scanned room to line up")
                HStack(spacing: 10) {
                    Button("Retry") { ar.relocalize() }
                        .buttonStyle(PillButton(fill: Color.white.opacity(0.16)))
                    // Carries on in a fresh world frame: the character still renders, but the probe's lights
                    // are no longer tied to the room, so they are treated as distant.
                    Button("Skip") {
                        ar.skipAlignment()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { flow.aligned() }
                    }
                    .buttonStyle(PillButton(fill: Color.white.opacity(0.16)))
                }

            case .place:
                HStack(spacing: 10) {
                    Label("Tap the floor where it stands", systemImage: "hand.tap")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                    if !ar.characterPlacementActive {
                        Button("Place") { ar.beginCharacterPlacement() }
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(.black.opacity(0.35), in: Capsule())

            case .done:
                CharacterLivePanel()
            }
        }
        .foregroundStyle(.white)
        .onAppear { reusable = flow.reusableFolder() }
        .onChange(of: flow.step) { _, s in if s == .start { reusable = flow.reusableFolder() } }
        .onChange(of: ar.lastSavedScan) { _, u in if u != nil { flow.scanSaved() } }
        .onChange(of: ar.lastProbeFinished) { _, u in if u != nil { flow.probeFinished() } }
        .onChange(of: ar.live.aligned) { _, a in if a != nil { flow.aligned() } }
        .onChange(of: ar.characterPlaced) { _, placed in if placed { flow.characterPlaced() } }
    }
}

/// The placed-character screen, kept to one row: move, relight, shutter, labels, tune. Sliders only when asked for.
private struct CharacterLivePanel: View {
    @ObservedObject var ar = ARManager.shared
    @ObservedObject var flow = CharacterFlow.shared
    @State private var tuning = false

    var body: some View {
        let l = ar.live
        VStack(spacing: 10) {
            if tuning && !l.recording { LightingControls() }
            if CharacterFlow.autoDemo && !tuning {
                Text([ar.lightingSummary ?? "no probe lighting", ar.lightingDebug].joined(separator: "\n"))
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .padding(6)
                    .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if ar.characterPlacementActive && !l.recording {
                Text("Tap the floor to move it")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.35), in: Capsule())
            }
            if l.recording {
                Text(String(format: "%02ld:%04.1f", Int(l.recSeconds) / 60, l.recSeconds.truncatingRemainder(dividingBy: 60)))
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
            }
            HStack(spacing: 14) {
                if !l.recording {
                    RoundIcon(icon: ar.characterPlacementActive ? "xmark" : "arrow.up.and.down.and.arrow.left.and.right",
                              active: ar.characterPlacementActive) { ar.beginCharacterPlacement() }
                    RoundIcon(icon: "light.beacon.max", active: ar.probeLightingActive, busy: ar.probeHDRProcessing) {
                        ar.applyLatestProbeLighting()
                    }
                }
                ShutterButton(active: l.recording, color: .red) { ar.toggleRecord() }
                if !l.recording {
                    RoundIcon(icon: "tag", active: ar.showLabels) { ar.showLabels.toggle() }
                    RoundIcon(icon: "slider.horizontal.3", active: tuning) { tuning.toggle() }
                }
            }
            if !l.recording {
                Button("New setup") { flow.restart() }
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .opacity(0.6)
            }
        }
    }
}

private struct RoundIcon: View {
    let icon: String
    var active = false
    var busy = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                if busy { ProgressView().tint(.white) } else { Image(systemName: icon).font(.system(size: 17, weight: .semibold)) }
            }
            .frame(width: 46, height: 46)
            .foregroundStyle(active ? Color.black : Color.white)
            .background(active ? Color.yellow : Color.white.opacity(0.16), in: Circle())
        }
        .disabled(busy)
    }
}

private struct Busy: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) { ProgressView().tint(.white); Text(text) }
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
    }
}

private struct StepsRow: View {
    let step: CharacterFlow.Step
    var body: some View {
        HStack(spacing: 6) {
            item("1 Scan", .scan)
            item("2 Probe", .probe)
            item("3 Place", .place)
        }
    }
    private func item(_ title: String, _ s: CharacterFlow.Step) -> some View {
        let done = step > s || step == .done
        let now = step == s
        return HStack(spacing: 4) {
            Image(systemName: done ? "checkmark.circle.fill" : (now ? "circle.inset.filled" : "circle"))
                .foregroundStyle(done ? Color.green : Color.white.opacity(now ? 1 : 0.5))
            Text(title)
        }
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }
}
