import SwiftUI
import UniformTypeIdentifiers

struct BrowserView: View {
    let connection: PhoneConnection
    @Environment(AppModel.self) private var model
    @State private var selection = Set<RemoteFile.ID>()
    @State private var sortOrder = [KeyPathComparator(\RemoteFile.name, comparator: .localizedStandard)]
    @State private var isDropTargeted = false
    @State private var newFolderName = ""
    @State private var showingNewFolder = false
    @State private var renaming: RemoteFile?
    @State private var renameText = ""
    @State private var pendingDelete: [RemoteFile] = []

    private var rows: [RemoteFile] {
        model.visibleFiles.sorted(using: sortOrder).sorted { $0.isDirectory && !$1.isDirectory }
    }

    private var selectedFiles: [RemoteFile] {
        model.visibleFiles.filter { selection.contains($0.id) }
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            PathBar()
            Divider()
            table
            Divider()
            statusBar
        }
        .navigationTitle(model.selectedDevice?.name ?? "XDroid")
        .navigationSubtitle(model.path)
        .toolbar { toolbar }
        .onChange(of: model.path) { selection = [] }
        .alert("New Folder", isPresented: $showingNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") { model.newFolder(named: newFolderName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") { if let file = renaming { model.rename(file, to: renameText) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } })) {
            Button("Delete", role: .destructive) { model.delete(pendingDelete) }
        } message: {
            Text("This permanently deletes them from the phone.")
        }
    }

    private var table: some View {
        Table(of: RemoteFile.self, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("Name", value: \.name, comparator: .localizedStandard) { file in
                Label {
                    Text(file.name).lineLimit(1)
                } icon: {
                    Image(systemName: file.icon)
                        .foregroundStyle(file.isDirectory ? Color.accentColor : Color.secondary)
                }
                .opacity(file.isHidden ? 0.55 : 1)
            }
            .width(min: 220, ideal: 360)
            TableColumn("Size", value: \.size) { file in
                Text(file.isDirectory ? "—" : file.size.formatted(.byteCount(style: .file)))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 70, ideal: 90)
            TableColumn("Date Modified", value: \.modified) { file in
                Text(file.modified.formatted(date: .abbreviated, time: .shortened))
                    .foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 170)
        } rows: {
            ForEach(rows) { file in
                TableRow(file)
                    .draggable(DraggedRemoteFile(file: file, connection: connection))
            }
        }
        .contextMenu(forSelectionType: RemoteFile.ID.self) { ids in
            contextMenu(for: model.visibleFiles.filter { ids.contains($0.id) })
        } primaryAction: { ids in
            if ids.count == 1, let file = model.visibleFiles.first(where: { ids.contains($0.id) }) {
                model.open(file)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            model.upload(urls)
            return true
        } isTargeted: {
            isDropTargeted = $0
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .background(Color.accentColor.opacity(0.06))
                    .overlay(alignment: .bottom) {
                        Text("Drop to copy into \((model.path as NSString).lastPathComponent)")
                            .padding(8)
                            .background(.regularMaterial, in: Capsule())
                            .padding()
                    }
                    .allowsHitTesting(false)
                    .padding(2)
            } else if let message = model.loadError {
                ContentUnavailableView {
                    Label("Can't open this folder", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") { Task { await model.reload() } }
                }
            } else if model.isLoading && rows.isEmpty {
                ProgressView()
            } else if rows.isEmpty {
                ContentUnavailableView("Empty folder", systemImage: "folder",
                                       description: Text("Drag files here from Finder to copy them to the phone."))
            }
        }
    }

    @ViewBuilder
    private func contextMenu(for items: [RemoteFile]) -> some View {
        if items.isEmpty {
            Button("New Folder…") { newFolderName = ""; showingNewFolder = true }
            Button("Upload Files…") { chooseFilesToUpload() }
        } else {
            if items.count == 1 {
                Button(items[0].isDirectory ? "Open" : "Open on Mac") { model.open(items[0]) }
                Divider()
            }
            Button("Download to \(AppModel.downloadFolder.lastPathComponent)") { model.downloadToDefaultFolder(items) }
            Button("Download To…") { chooseDownloadFolder(for: items) }
            Divider()
            if items.count == 1 {
                Button("Rename…") { renameText = items[0].name; renaming = items[0] }
            }
            Button("Delete…", role: .destructive) { pendingDelete = items }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        @Bindable var model = model
        ToolbarItemGroup(placement: .navigation) {
            Button { model.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(model.backStack.isEmpty)
                .help("Back")
                .keyboardShortcut("[", modifiers: .command)
            Button { model.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(model.forwardStack.isEmpty)
                .help("Forward")
                .keyboardShortcut("]", modifiers: .command)
            Button { model.goUp() } label: { Image(systemName: "arrow.up") }
                .disabled(model.path == "/")
                .help("Enclosing folder")
                .keyboardShortcut(.upArrow, modifiers: .command)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { chooseFilesToUpload() } label: { Label("Upload", systemImage: "square.and.arrow.up") }
                .help("Copy files from the Mac into this folder")
            Button { model.downloadToDefaultFolder(selectedFiles) } label: { Label("Download", systemImage: "square.and.arrow.down") }
                .disabled(selection.isEmpty)
                .help("Copy selected items to \(AppModel.downloadFolder.lastPathComponent)")
            Button { newFolderName = ""; showingNewFolder = true } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .help("New folder")
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button { pendingDelete = selectedFiles } label: { Label("Delete", systemImage: "trash") }
                .disabled(selection.isEmpty)
                .help("Delete from phone")
                .keyboardShortcut(.delete, modifiers: .command)
            Toggle(isOn: $model.showHidden) { Label("Hidden Files", systemImage: "eye") }
                .help("Show hidden files")
            Button { Task { await model.reload() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Refresh")
                .keyboardShortcut("r", modifiers: .command)
        }
    }

    private var statusBar: some View {
        HStack {
            if model.isLoading { ProgressView().controlSize(.mini) }
            Text(selection.isEmpty ? "\(rows.count) items" : "\(selection.count) of \(rows.count) selected")
            Spacer()
            if let free = model.freeSpace {
                Text("\(free.formatted(.byteCount(style: .file))) available")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private var deleteTitle: String {
        pendingDelete.count == 1 ? "Delete “\(pendingDelete[0].name)”?" : "Delete \(pendingDelete.count) items?"
    }

    private func chooseFilesToUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Upload"
        if panel.runModal() == .OK { model.upload(panel.urls) }
    }

    private func chooseDownloadFolder(for items: [RemoteFile]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Download Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        model.download(items, to: folder) {
            NSWorkspace.shared.activateFileViewerSelecting(items.map { folder.appendingPathComponent($0.name) })
        }
    }
}

/// Clickable breadcrumb for the current device path.
struct PathBar: View {
    @Environment(AppModel.self) private var model

    private var crumbs: [(name: String, path: String)] {
        var result: [(String, String)] = [("/", "/")]
        var current = ""
        for part in model.path.split(separator: "/") {
            current += "/" + part
            result.append((current == model.home ? "Internal Storage" : String(part), current))
        }
        // Inside main storage, start the trail there rather than at the filesystem root.
        if let home = model.home, let index = result.firstIndex(where: { $0.1 == home }) { result.removeFirst(index) }
        return result
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                    if index > 0 {
                        Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
                    }
                    Button(crumb.name) { model.navigate(to: crumb.path) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(index == crumbs.count - 1 ? Color.primary : Color.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}
