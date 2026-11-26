import SwiftUI

/// The Files tab: a browser over Documents/Projects. It opens at the active capture folder (back goes up a level).
struct FilesView: View {
    @ObservedObject var store = ProjectStore.shared
    @State private var stack: [String]

    init() {
        let s = ProjectStore.shared
        _stack = State(initialValue: s.ancestors(s.active))
    }

    var body: some View {
        NavigationStack(path: $stack) {
            FolderView(path: "")
                .navigationDestination(for: String.self) { FolderView(path: $0) }
        }
        .fontDesign(.rounded)
        .onAppear { store.refresh() }
    }
}

/// One folder level: "Capture here", its sub-folders, then its own captures grouped by kind.
struct FolderView: View {
    let path: String
    @ObservedObject var store = ProjectStore.shared
    @State private var folders: [String] = []
    @State private var summaries: [String: String] = [:]
    @State private var items: [ProjectStore.Kind: [URL]] = [:]
    @State private var sizes: [String: String] = [:]
    @State private var generation = 0
    @State private var showNew = false
    @State private var newName = ""
    @State private var renaming: String? = nil
    @State private var renameText = ""
    @State private var deleting: String? = nil
    @State private var deleteNote = ""

    init(path: String) { self.path = path }

    private var isRoot: Bool { path.isEmpty }
    private var nothingHere: Bool { folders.isEmpty && items.values.allSatisfy { $0.isEmpty } }

    var body: some View {
        List {
            Section {
                if isRoot {
                    Label("Capturing into \(store.active)", systemImage: "scope")
                        .foregroundStyle(.secondary)
                } else if store.active == path {
                    Label("New captures go here", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Button { store.select(path) } label: {
                        Label("Capture here", systemImage: "scope").fontWeight(.semibold)
                    }
                }
            } footer: {
                Text(isRoot ? "One folder per location or video. Folders can hold sub-folders." : "Projects/" + path)
            }

            if !folders.isEmpty {
                Section("Folders") {
                    ForEach(folders, id: \.self) { folderRow($0) }
                }
            }

            if !isRoot {
                ForEach(ProjectStore.Kind.allCases, id: \.self) { kind in
                    let list = items[kind] ?? []
                    if !list.isEmpty {
                        Section(kind.title) {
                            ForEach(list, id: \.self) { itemRow($0, kind) }
                                .onDelete { idx in
                                    for i in idx { store.deleteItem(list[i]) }
                                }
                        }
                    }
                }
            }

            if nothingHere {
                Text(isRoot ? "No folders yet. Tap + to make one." : "Empty. Tap Capture here, then scan, probe or record. + adds a sub-folder.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Text("Files are also in the Files app (On My iPhone \u{203A} ARCapture) and in Finder when the phone is plugged into a Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(isRoot ? "Files" : store.folderName(path))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isRoot {
                    ShareLink(item: store.url(path)) { Image(systemName: "square.and.arrow.up") }
                }
                Button { newName = ""; showNew = true } label: { Image(systemName: "folder.badge.plus") }
            }
        }
        .alert("New folder", isPresented: $showNew) {
            TextField("e.g. kitchen", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Create") { store.create(newName, in: path, select: false) }
            Button("Create and capture there") { store.create(newName, in: path, select: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(isRoot ? "A top-level folder." : "Inside " + store.folderName(path) + ".")
        }
        .alert("Rename folder", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { f in
            TextField("Name", text: $renameText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Rename") { store.rename(f, to: renameText) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete folder?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { f in
            Button("Delete", role: .destructive) { store.delete(f) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(deleteNote)
        }
        .onAppear { reload() }
        .onChange(of: store.revision) { _, _ in reload() }
    }

    // MARK: rows

    private func folderRow(_ f: String) -> some View {
        let isActive = store.active == f
        let holdsActive = store.active.hasPrefix(f + "/")
        return NavigationLink(value: f) {
            HStack(spacing: 12) {
                Image(systemName: isActive || holdsActive ? "folder.fill" : "folder")
                    .font(.system(size: 18))
                    .foregroundStyle(isActive ? Color.green : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.folderName(f)).font(.system(size: 16, weight: .semibold, design: .rounded))
                    Text(summaries[f] ?? " ").font(.system(size: 12, weight: .regular, design: .rounded)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if isActive {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // Not role: .destructive, which would remove the row before the confirmation.
            Button { askDelete(f) } label: { Label("Delete", systemImage: "trash") }.tint(.red)
            Button { askRename(f) } label: { Label("Rename", systemImage: "pencil") }.tint(.indigo)
        }
        .contextMenu {
            Button { store.select(f) } label: { Label("Capture here", systemImage: "scope") }
            Button { askRename(f) } label: { Label("Rename", systemImage: "pencil") }
            ShareLink(item: store.url(f)) { Label("Share", systemImage: "square.and.arrow.up") }
            Button(role: .destructive) { askDelete(f) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func itemRow(_ u: URL, _ kind: ProjectStore.Kind) -> some View {
        HStack(spacing: 10) {
            Image(systemName: kind.icon).foregroundStyle(.secondary).frame(width: 22)
            Text(u.lastPathComponent)
                .font(.system(size: 14, weight: .regular, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(sizes[u.path] ?? "\u{2026}")
                .font(.system(size: 12, weight: .regular, design: .rounded)).foregroundStyle(.secondary)
            ShareLink(item: u) { Image(systemName: "square.and.arrow.up") }
                .buttonStyle(.borderless)
        }
        .contextMenu {
            ShareLink(item: u) { Label("Share", systemImage: "square.and.arrow.up") }
            Button(role: .destructive) { store.deleteItem(u) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    // MARK: actions

    private func askRename(_ f: String) {
        renameText = store.folderName(f)
        renaming = f
    }

    private func askDelete(_ f: String) {
        let t = store.totals(f)
        var parts: [String] = []
        if t.items > 0 { parts.append(t.items == 1 ? "1 capture" : "\(t.items) captures") }
        if t.folders > 0 { parts.append(t.folders == 1 ? "1 sub-folder" : "\(t.folders) sub-folders") }
        let what = parts.isEmpty ? "is empty." : "contains " + parts.joined(separator: " and ") + "."
        var note = "\u{201C}\(store.folderName(f))\u{201D} " + what
        if store.active == f || store.active.hasPrefix(f + "/") {
            note += " New captures will go to another folder."
        }
        deleteNote = note + " This can\u{2019}t be undone."
        deleting = f
    }

    private func reload() {
        let subs = store.subfolders(path)
        var sums: [String: String] = [:]
        for f in subs { sums[f] = store.summary(f) }
        var its: [ProjectStore.Kind: [URL]] = [:]
        if !isRoot {
            for k in ProjectStore.Kind.allCases { its[k] = store.items(k, in: path) }
        }
        folders = subs
        summaries = sums
        items = its
        // Sizes walk every file of every item, so compute them off the main thread; only the latest request lands.
        generation += 1
        let g = generation
        let urls = its.values.flatMap { $0 }
        DispatchQueue.global(qos: .utility).async {
            var out: [String: String] = [:]
            for u in urls { out[u.path] = ProjectStore.shared.sizeString(u) }
            DispatchQueue.main.async {
                if g == generation { sizes = out }
            }
        }
    }
}
