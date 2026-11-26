import Foundation
import SwiftUI

/// Capture folders. Folders nest freely under Documents/Projects, and any folder can hold sub-folders as well as
/// its own captures:
///   Documents/Projects/<path>/scans/scan_001/
///   Documents/Projects/<path>/light/probe_001/
///   Documents/Projects/<path>/takes/take_001_<label>/
/// Everything captured goes into the active folder. Its `<path>` is relative to Projects ("kitchen", "kitchen/day2").
/// The kind directories (scans/light/takes) are never user folders, and the root itself only holds folders.
final class ProjectStore: ObservableObject {
    static let shared = ProjectStore()

    /// Active capture folder, relative to `root`, e.g. "kitchen" or "kitchen/day2". Persisted under the old key:
    /// an old flat folder name is already a valid relative path.
    @Published private(set) var active: String = ""
    /// Bumped whenever something is written, so lists refresh.
    @Published var revision: Int = 0

    let root: URL
    private let fm = FileManager.default
    private static let activeKey = "activeProject"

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
        var icon: String {
            switch self {
            case .scans: return "cube.transparent"
            case .light: return "sun.max"
            case .takes: return "record.circle"
            }
        }
    }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        root = docs.appendingPathComponent("Projects", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        active = UserDefaults.standard.string(forKey: ProjectStore.activeKey) ?? ""
        ensureActive()
    }

    // MARK: - Paths ("/"-separated, relative to root; "" is the root)

    func url(_ path: String) -> URL {
        path.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1), isDirectory: true) }
    }
    func folderName(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? "Projects" }
    func parentPath(_ path: String) -> String { path.split(separator: "/").dropLast().joined(separator: "/") }
    func joinPath(_ parent: String, _ name: String) -> String { parent.isEmpty ? name : parent + "/" + name }
    /// "kitchen/day2" -> ["kitchen", "kitchen/day2"] (a navigation stack down to that folder).
    func ancestors(_ path: String) -> [String] {
        let parts = path.split(separator: "/")
        return parts.indices.map { parts[...$0].joined(separator: "/") }
    }

    /// Normalised relative path ("a//b/" -> "a/b"), or nil if it would leave the root, touch a hidden entry,
    /// or point inside a scans/light/takes directory.
    func clean(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        for (i, p) in parts.enumerated() where p.hasPrefix(".") || (i > 0 && Kind(rawValue: p) != nil) {
            return nil
        }
        return parts.joined(separator: "/")
    }

    private func isDir(_ u: URL) -> Bool {
        var d: ObjCBool = false
        return fm.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue
    }

    // MARK: - Listing

    /// Child folders of `path` as relative paths, without the kind directories (the root has none, so a legacy
    /// top-level folder named e.g. "light" still shows up).
    func subfolders(_ path: String) -> [String] {
        let base = url(path)
        let names = (try? fm.contentsOfDirectory(atPath: base.path)) ?? []
        return names
            .filter { !$0.hasPrefix(".") && (path.isEmpty || Kind(rawValue: $0) == nil) && isDir(base.appendingPathComponent($0)) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { joinPath(path, $0) }
    }

    /// Capture items of one kind directly inside folder `path`.
    func items(_ kind: Kind, in path: String) -> [URL] {
        let d = url(path).appendingPathComponent(kind.rawValue, isDirectory: true)
        let names = (try? fm.contentsOfDirectory(atPath: d.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted().map { d.appendingPathComponent($0, isDirectory: true) }
    }

    /// Capture items of one kind in the active folder.
    func items(_ kind: Kind) -> [URL] { items(kind, in: active) }

    /// One-line contents of a folder row, e.g. "2 folders · 3 scans · 1 probe".
    func summary(_ path: String) -> String {
        var parts: [String] = []
        let f = subfolders(path).count
        if f > 0 { parts.append(f == 1 ? "1 folder" : "\(f) folders") }
        for k in Kind.allCases {
            let n = items(k, in: path).count
            if n > 0 { parts.append("\(n) \(k.prefix)" + (n == 1 ? "" : "s")) }
        }
        return parts.isEmpty ? "Empty" : parts.joined(separator: " \u{00B7} ")
    }

    /// Everything below `path` at any depth: sub-folders and capture items.
    func totals(_ path: String) -> (folders: Int, items: Int) {
        var folders = 0
        var count = Kind.allCases.reduce(0) { $0 + items($1, in: path).count }
        for sub in subfolders(path) {
            let t = totals(sub)
            folders += 1 + t.folders
            count += t.items
        }
        return (folders, count)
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

    // MARK: - Active folder

    var activeURL: URL { url(active) }

    /// Top-bar label: "kitchen", "kitchen › day2", or "… › day2 › b" for deeper folders.
    var activeTitle: String {
        let parts = active.split(separator: "/")
        return (parts.count > 2 ? "\u{2026} \u{203A} " : "") + parts.suffix(2).joined(separator: " \u{203A} ")
    }

    /// Makes `path` the capture folder (never the root).
    func select(_ path: String) {
        guard let p = clean(path), !p.isEmpty else { return }
        try? fm.createDirectory(at: url(p), withIntermediateDirectories: true)
        active = p
        UserDefaults.standard.set(p, forKey: ProjectStore.activeKey)
        revision += 1
    }

    /// Keeps `active` on an existing folder: its nearest surviving ancestor, else the first top-level folder,
    /// else a new "Untitled".
    private func ensureActive() {
        var p = clean(active) ?? ""
        while !p.isEmpty && !isDir(url(p)) { p = parentPath(p) }
        if p.isEmpty { p = subfolders("").first ?? create("Untitled", select: false) }
        if p != active { select(p) }
    }

    /// Re-reads the disk (e.g. after changes in the Files app) and refreshes lists.
    func refresh() {
        ensureActive()
        revision += 1
    }

    // MARK: - Folder edits (never the root, never outside it)

    /// Makes a uniquely named sub-folder of `parent` ("" = top level) and returns its path.
    @discardableResult
    func create(_ rawName: String, in parent: String = "", select makeActive: Bool = true) -> String {
        let par = clean(parent) ?? ""
        let path = joinPath(par, uniqueName(rawName, in: par))
        try? fm.createDirectory(at: url(path), withIntermediateDirectories: true)
        if makeActive { self.select(path) } else { revision += 1 }
        return path
    }

    /// Renames folder `path` and returns its new path. `active` follows if it is that folder or inside it.
    @discardableResult
    func rename(_ path: String, to rawName: String) -> String? {
        guard let p = clean(path), !p.isEmpty, p == path else { return nil }
        let par = parentPath(p)
        let dest = joinPath(par, uniqueName(rawName, in: par, keeping: folderName(p)))
        guard dest != p else { return p }
        do { try fm.moveItem(at: url(p), to: url(dest)) } catch { return nil }
        if active == p || active.hasPrefix(p + "/") {
            self.select(dest + String(active.dropFirst(p.count)))
        } else {
            revision += 1
        }
        return dest
    }

    /// Deletes folder `path` with everything in it. If that removed the active folder, another one is picked.
    func delete(_ path: String) {
        guard let p = clean(path), !p.isEmpty, p == path else { return }
        try? fm.removeItem(at: url(p))
        ensureActive()
        revision += 1
    }

    /// Deletes one capture item (a directory inside scans/light/takes under the root).
    func deleteItem(_ item: URL) {
        let u = item.standardizedFileURL
        guard u.path.hasPrefix(root.standardizedFileURL.path + "/"),
              Kind(rawValue: u.deletingLastPathComponent().lastPathComponent) != nil else { return }
        try? fm.removeItem(at: u)
        revision += 1
    }

    /// Sanitised, collision-free folder name inside `parent`. `current` is the folder's own name when renaming.
    private func uniqueName(_ raw: String, in parent: String, keeping current: String? = nil) -> String {
        var base = raw.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasPrefix(".") { base.removeFirst() }
        base = String(base.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = "Untitled" }
        let dir = url(parent)
        func taken(_ n: String) -> Bool {
            n != current && (Kind(rawValue: n.lowercased()) != nil || fm.fileExists(atPath: dir.appendingPathComponent(n).path))
        }
        var candidate = base
        var i = 2
        while taken(candidate) {
            candidate = "\(base) \(i)"
            i += 1
        }
        return candidate
    }

    // MARK: - Capture items (active folder)

    func dir(_ kind: Kind) -> URL {
        let d = activeURL.appendingPathComponent(kind.rawValue, isDirectory: true)
        try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Creates and returns a fresh numbered folder in the active folder, e.g. take_004_kitchen-S03.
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

    /// Newest scan in the active folder that has a saved ARKit world map (used for relocalizing).
    func latestScanWithMap() -> URL? {
        items(.scans).reversed().first { fm.fileExists(atPath: $0.appendingPathComponent("worldmap.arexperience").path) }
    }
}
