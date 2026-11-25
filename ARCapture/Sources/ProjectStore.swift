import Foundation
import SwiftUI

/// Folders ("projects"). Everything captured goes into the active folder:
///   Documents/Projects/<folder>/scans/scan_001/
///   Documents/Projects/<folder>/light/probe_001/
///   Documents/Projects/<folder>/takes/take_001_<label>/
final class ProjectStore: ObservableObject {
    static let shared = ProjectStore()

    @Published private(set) var projects: [String] = []
    @Published private(set) var active: String = ""
    /// Bumped whenever something is written, so lists refresh.
    @Published var revision: Int = 0

    let root: URL
    private let fm = FileManager.default

    enum Kind: String, CaseIterable {
        case scans, light, takes
        var prefix: String {
            switch self {
            case .scans: return "scan"
            case .light: return "probe"
            case .takes: return "take"
            }
        }
        var title: String {
            switch self {
            case .scans: return "Scans"
            case .light: return "Light probes"
            case .takes: return "Takes"
            }
        }
    }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        root = docs.appendingPathComponent("Projects", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        refresh()
        let saved = UserDefaults.standard.string(forKey: "activeProject") ?? ""
        if projects.isEmpty { _ = create("Untitled") }
        if !saved.isEmpty && projects.contains(saved) {
            active = saved
        } else if active.isEmpty {
            active = projects.first ?? "Untitled"
        }
    }

    func refresh() {
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        projects = names.filter { name in
            var isDir: ObjCBool = false
            return !name.hasPrefix(".") && fm.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDir) && isDir.boolValue
        }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        revision += 1
    }

    @discardableResult
    func create(_ rawName: String) -> String {
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if name.isEmpty { name = "Untitled" }
        var candidate = name
        var n = 2
        while fm.fileExists(atPath: root.appendingPathComponent(candidate).path) {
            candidate = "\(name) \(n)"
            n += 1
        }
        let url = root.appendingPathComponent(candidate, isDirectory: true)
        for k in Kind.allCases {
            try? fm.createDirectory(at: url.appendingPathComponent(k.rawValue, isDirectory: true), withIntermediateDirectories: true)
        }
        refresh()
        select(candidate)
        return candidate
    }

    func select(_ name: String) {
        active = name
        UserDefaults.standard.set(name, forKey: "activeProject")
        revision += 1
    }

    func delete(_ name: String) {
        try? fm.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
        refresh()
        if active == name {
            if projects.isEmpty { _ = create("Untitled") } else { select(projects[0]) }
        }
    }

    func deleteItem(_ url: URL) {
        try? fm.removeItem(at: url)
        revision += 1
    }

    var activeURL: URL { root.appendingPathComponent(active, isDirectory: true) }

    func dir(_ kind: Kind) -> URL {
        let d = activeURL.appendingPathComponent(kind.rawValue, isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Creates and returns a fresh numbered folder, e.g. take_004_kitchen-S03.
    func newItem(_ kind: Kind, label: String? = nil) -> URL {
        let d = dir(kind)
        let existing = items(kind).count
        var n = existing + 1
        var url: URL
        repeat {
            var name = String(format: "%@_%03ld", kind.prefix, n)
            if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                let clean = label.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "-")
                name += "_" + clean
            }
            url = d.appendingPathComponent(name, isDirectory: true)
            n += 1
        } while fm.fileExists(atPath: url.path)
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        revision += 1
        return url
    }

    func items(_ kind: Kind) -> [URL] {
        let d = activeURL.appendingPathComponent(kind.rawValue, isDirectory: true)
        let names = (try? fm.contentsOfDirectory(atPath: d.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted().map { d.appendingPathComponent($0, isDirectory: true) }
    }

    /// Newest scan in the active folder that has a saved ARKit world map (used for relocalizing).
    func latestScanWithMap() -> URL? {
        items(.scans).reversed().first { fm.fileExists(atPath: $0.appendingPathComponent("worldmap.arexperience").path) }
    }

    func count(_ kind: Kind, in project: String) -> Int {
        let d = root.appendingPathComponent(project).appendingPathComponent(kind.rawValue)
        return ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).filter { !$0.hasPrefix(".") }.count
    }

    func sizeString(_ url: URL) -> String {
        var total: Int64 = 0
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in e {
                total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }
}
