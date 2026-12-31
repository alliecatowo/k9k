import AppKit
import SwiftUI

/// Bounded, symlink-safe loader for local manifest YAML files.
enum ManifestWorkspaceLoader {
    static func readSources(_ files: [URL], maxBytes: Int = FeatureLimits.maxManifestWorkspaceBytes) throws -> String {
        var totalBytes = 0
        var parts: [String] = []
        for file in files.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
            let remaining = maxBytes - totalBytes
            guard remaining >= 0 else {
                throw CocoaError(.fileReadTooLarge, userInfo: [NSFilePathErrorKey: file.path])
            }
            let data = try BoundedFileReader.readRegularFile(at: file, maxBytes: remaining)
            totalBytes += data.count
            guard let text = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding, userInfo: [NSFilePathErrorKey: file.path])
            }
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(text)
            }
        }
        return parts.joined(separator: "\n---\n")
    }
}

/// A native manifest-directory workspace. It deliberately treats files as
/// local source material only: discovery, validation, UID pinning, and every
/// Kubernetes mutation remain in the bundled client-go helper.
struct ManifestWorkspaceView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var workspaceRoot: ManifestWorkspaceEntry?
    @State private var selectedEntryIDs = Set<String>()
    @State private var selectedFiles: [URL] = []
    @State private var source = ""
    @State private var statusMessage: String?
    @State private var inlineError: String?
    @State private var isWorking = false
    @State private var applyConfirmation = false
    @State private var deleteConfirmation = false
    @State private var appliedBatch: ManifestBatchApplyResult?
    @State private var diffResult: ManifestDiffResult?
    @State private var diffPresented = false
    @State private var validatedBatch: ManifestBatchApplyResult?
    @State private var batchPreviewPresented = false

    /// Returns only the resources that this batch newly created on the cluster.
    /// Pre-existing objects that were merely updated must never be offered for
    /// batch removal, otherwise deleting the batch destroys unrelated data.
    nonisolated static func createdIdentities(in batch: ManifestBatchApplyResult) -> [ManifestIdentity] {
        batch.items.filter { $0.created == true }.map(\.identity)
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack {
                    Button("Open Manifest Directory…") { openWorkspace() }
                        .disabled(isWorking || appliedBatch != nil)
                    Button("Reload from Disk") { reloadWorkspace() }
                        .disabled(workspaceRoot == nil || isWorking || appliedBatch != nil)
                        .help("Rescan the selected local workspace. K9k never watches or changes files in the background.")
                    Spacer()
                }
                .padding()
                Divider()

                if let root = workspaceRoot {
                    List(selection: $selectedEntryIDs) {
                        OutlineGroup([root], children: \.children) { entry in
                            Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc.text")
                                .tag(entry.id)
                        }
                    }
                    .listStyle(.sidebar)
                    .disabled(isWorking || appliedBatch != nil)
                    .onChange(of: selectedEntryIDs) { _, values in
                        guard appliedBatch == nil else { return }
                        let entries = values.compactMap(root.entry(id:))
                        select(entries)
                    }
                } else {
                    ContentUnavailableView(
                        "No Manifest Workspace",
                        systemImage: "folder",
                        description: Text("Choose a YAML file or directory to browse its manifest hierarchy.")
                    )
                }
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 310, max: 400)
        } detail: {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(workspaceTitle).font(.headline)
                        Text(scopeDescription)
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                            .lineLimit(2)
                    }
                    Spacer()
                    if let selectedEntry, let parent = workspaceRoot?.parentID(of: selectedEntry.id) {
                        Button("Up") { selectedEntryIDs = [parent] }
                            .disabled(isWorking || appliedBatch != nil)
                            .help("Select the containing manifest directory")
                    }
                    if let root = workspaceRoot {
                        Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([selectedEntry?.url ?? root.url]) }
                            .help("Reveal the selected manifest or workspace in Finder")
                    }
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isWorking)
                }
                .padding()
                Divider()

                if let inlineError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(inlineError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                        Spacer()
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.08))
                    Divider()
                }

                if source.isEmpty {
                    ContentUnavailableView(
                        "Select a Manifest",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text("Select a YAML file to operate on it, or a directory to operate on every YAML file beneath it.")
                    )
                } else {
                    SyntaxHighlightedTextView(
                        source: source,
                        language: .yaml,
                        accessibilityLabel: "Selected manifest YAML preview"
                    )
                    .padding(12)
                    .background(.background)
                }

                Divider()
                HStack(spacing: 10) {
                    Text(statusMessage ?? "K9k validates selected YAML through active-cluster discovery before applying. A directory operation is never transactional.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        .lineLimit(2)
                    Spacer()
                    if let appliedBatch {
                        let removable = Self.createdIdentities(in: appliedBatch)
                        Menu("Follow Result") {
                            ForEach(appliedBatch.items, id: \.identity) { document in
                                Button("\(document.identity.kind) · \(document.identity.namespace ?? "cluster") / \(document.identity.name)") {
                                    follow(document)
                                }
                            }
                        }
                        .disabled(isWorking)
                        Button("Select Another Scope") {
                            self.appliedBatch = nil
                            inlineError = nil
                            statusMessage = "Select files or reload from disk to prepare another manifest scope."
                        }
                        .disabled(isWorking)
                        Button("Prepare Removal…") { prepareRemoval(removable) }
                            .disabled(isWorking || store.isReadOnly || removable.isEmpty || removable.contains { $0.uid.isEmpty })
                            .help(removable.isEmpty
                                ? "All applied items updated pre-existing objects; none can be removed as newly created."
                                : "Preflight UID-pinned deletion of the \(removable.count) newly created object\(removable.count == 1 ? "" : "s").")
                    } else {
                        if validatedBatch != nil {
                            Button("Review Preview") { batchPreviewPresented = true }
                                .help("Review the exact Kubernetes identities returned by dry-run validation")
                        }
                        Button("Compare with Live") { compareWithLive() }
                            .disabled(isWorking || source.isEmpty || selectedFiles.count != 1)
                            .help("Compare exactly one selected YAML file to its UID-pinned live object")
                        Button("Validate") { validate() }
                            .disabled(isWorking || source.isEmpty)
                        Button("Apply Selected Scope…") { applyConfirmation = true }
                            .keyboardShortcut(.defaultAction)
                            .disabled(isWorking || source.isEmpty || store.isReadOnly)
                    }
                }
                .padding()
            }
        }
        .frame(minWidth: 980, minHeight: 680)
        .interactiveDismissDisabled(isWorking)
        .confirmationDialog("Apply selected manifest scope?", isPresented: $applyConfirmation, titleVisibility: .visible) {
            Button("Apply \(scopeOperationLabel)", role: .destructive) { apply() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("K9k will resolve every selected document through live discovery and dry-run the complete scope before non-forced server-side apply. Kubernetes cannot transact arbitrary resources, so a later write may fail after an earlier write succeeds.")
        }
        .confirmationDialog("Delete newly created manifest objects?", isPresented: $deleteConfirmation, titleVisibility: .visible) {
            let removableCount = appliedBatch.map { Self.createdIdentities(in: $0).count } ?? 0
            Button("Delete \(removableCount) Newly Created Object\(removableCount == 1 ? "" : "s")", role: .destructive) { deleteAppliedBatch() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only objects newly created by this import are included. Pre-existing resources that were merely updated are excluded. Deletes are UID-preconditioned, but Kubernetes cannot make this cross-resource operation atomic.")
        }
        .sheet(isPresented: $diffPresented) {
            if let diffResult { ManifestDiffView(result: diffResult) }
        }
        .sheet(isPresented: $batchPreviewPresented) {
            if let validatedBatch { ManifestBatchPreviewView(result: validatedBatch) }
        }
    }

    private var workspaceTitle: String {
        guard let root = workspaceRoot else { return "Manifest Workspace" }
        return root.url.lastPathComponent
    }

    private var scopeDescription: String {
        guard !selectedFiles.isEmpty else { return "Choose a file or directory from the hierarchy." }
        let names = selectedFiles.prefix(2).map(\.lastPathComponent).joined(separator: ", ")
        let tail = selectedFiles.count > 2 ? " + \(selectedFiles.count - 2) more" : ""
        return "\(selectedFiles.count) YAML file\(selectedFiles.count == 1 ? "" : "s"): \(names)\(tail)"
    }

    private var scopeOperationLabel: String {
        selectedFiles.count == 1 ? "Manifest" : "\(selectedFiles.count) YAML Files"
    }

    private var selectedEntry: ManifestWorkspaceEntry? {
        guard selectedEntryIDs.count == 1,
              let id = selectedEntryIDs.first else { return nil }
        return workspaceRoot?.entry(id: id)
    }

    private func openWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        if store.isDisposableOnly {
            panel.directoryURL = FileManager.default.temporaryDirectory
        }
        Task { @MainActor in
            let response = await panel.begin()
            guard response == .OK, let url = panel.url else { return }
            do {
                guard let root = try ManifestWorkspaceEntry.scan(url: url) else {
                    statusMessage = "No .yaml or .yml files were found in the selected location."
                    inlineError = nil
                    return
                }
                workspaceRoot = root
                appliedBatch = nil
                validatedBatch = nil
                inlineError = nil
                selectedEntryIDs = [root.id]
                select([root])
            } catch {
                statusMessage = "K9k could not read the selected workspace."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }

    private func reloadWorkspace() {
        guard let existing = workspaceRoot else { return }
        let preservedSelection = selectedEntryIDs
        do {
            guard let reloaded = try ManifestWorkspaceEntry.scan(url: existing.url) else {
                workspaceRoot = nil
                selectedEntryIDs = []
                selectedFiles = []
                source = ""
                validatedBatch = nil
                inlineError = nil
                statusMessage = "No .yaml or .yml files remain in this workspace."
                return
            }
            workspaceRoot = reloaded
            let retained = Set(preservedSelection.filter { reloaded.entry(id: $0) != nil })
            selectedEntryIDs = retained.isEmpty ? [reloaded.id] : retained
            select(selectedEntryIDs.compactMap(reloaded.entry(id:)))
            validatedBatch = nil
            inlineError = nil
            statusMessage = "Reloaded the local workspace. Select files with Command-click to change the batch scope."
        } catch {
            statusMessage = "K9k could not reload the local workspace; the current preview was kept."
            inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
        }
    }

    private func select(_ entries: [ManifestWorkspaceEntry]) {
        do {
            let files = Array(Set(entries.flatMap(\.descendantFiles))).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            selectedFiles = files
            source = try ManifestWorkspaceLoader.readSources(files)
            validatedBatch = nil
            inlineError = nil
            statusMessage = "Selected \(entries.count) item\(entries.count == 1 ? "" : "s") containing \(files.count) YAML file\(files.count == 1 ? "" : "s")."
        } catch {
            source = ""
            selectedFiles = []
            statusMessage = "K9k could not load the selected YAML."
            inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
        }
    }

    private func follow(_ document: ManifestDocument) {
        guard !isWorking else { return }
        isWorking = true
        inlineError = nil
        Task {
            defer { isWorking = false }
            let opened = await store.openImportedManifest(document)
            if opened {
                dismiss()
            } else if let error = store.errorMessage {
                inlineError = SensitiveMetadataRedactor.redactText(error)
                store.errorMessage = nil
            }
        }
    }

    private func validate() {
        isWorking = true
        inlineError = nil
        Task {
            defer { isWorking = false }
            do {
                let result = try await store.importMixedManifests(source: source, confirm: false)
                validatedBatch = result
                statusMessage = "Validated \(result.items.count) Kubernetes document\(result.items.count == 1 ? "" : "s") — no changes applied."
            } catch {
                statusMessage = "Validation failed; no changes were applied."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }

    private func compareWithLive() {
        isWorking = true
        inlineError = nil
        Task {
            defer { isWorking = false }
            do {
                diffResult = try await store.diffImportedManifest(source: source)
                diffPresented = true
            } catch {
                statusMessage = "Comparison failed. Select exactly one live YAML object and verify it is served by this cluster."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }

    private func apply() {
        isWorking = true
        inlineError = nil
        Task {
            defer { isWorking = false }
            do {
                let result = try await store.importMixedManifests(source: source, confirm: true)
                appliedBatch = result
                validatedBatch = result
                let createdCount = Self.createdIdentities(in: result).count
                if createdCount == 0 {
                    statusMessage = "Applied \(result.items.count) object\(result.items.count == 1 ? "" : "s") (all updated existing resources; none eligible for removal)."
                } else {
                    statusMessage = "Applied \(result.items.count) object\(result.items.count == 1 ? "" : "s") (\(createdCount) newly created and eligible for UID-pinned removal)."
                }
                await store.loadResources()
            } catch {
                statusMessage = "Apply failed. Earlier documents may have been applied."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }

    private func prepareRemoval(_ identities: [ManifestIdentity]) {
        guard !identities.isEmpty, !identities.contains(where: { $0.uid.isEmpty }) else { return }
        isWorking = true
        inlineError = nil
        Task {
            defer { isWorking = false }
            do {
                let result = try await store.deleteImportedManifestBatch(identities, confirm: false)
                statusMessage = "Deletion preflight passed for \(result.items.count) newly created object\(result.items.count == 1 ? "" : "s"). No objects were removed."
                deleteConfirmation = true
            } catch {
                statusMessage = "Deletion preflight failed; no objects were removed."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }

    private func deleteAppliedBatch() {
        guard let appliedBatch else { return }
        let removable = Self.createdIdentities(in: appliedBatch)
        guard !removable.isEmpty, !removable.contains(where: { $0.uid.isEmpty }) else { return }
        isWorking = true
        inlineError = nil
        Task {
            defer { isWorking = false }
            do {
                let result = try await store.deleteImportedManifestBatch(removable, confirm: true)
                self.appliedBatch = nil
                statusMessage = "Deleted \(result.items.count) newly created object\(result.items.count == 1 ? "" : "s")."
                await store.loadResources()
            } catch {
                statusMessage = "Deletion failed. Earlier objects may already be deleted; refresh the cluster before retrying."
                inlineError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }
}

struct ManifestWorkspaceEntry: Identifiable, Hashable {
    private static let maxScanDepth = 32

    let url: URL
    let isDirectory: Bool
    let children: [ManifestWorkspaceEntry]?

    var id: String { url.standardizedFileURL.path }
    var name: String { url.lastPathComponent }

    var descendantFiles: [URL] {
        if !isDirectory { return [url] }
        return (children ?? []).flatMap(\.descendantFiles)
    }

    func entry(id: String) -> ManifestWorkspaceEntry? {
        if self.id == id { return self }
        for child in children ?? [] {
            if let found = child.entry(id: id) { return found }
        }
        return nil
    }

    /// Returns the visible hierarchy parent without consulting the filesystem.
    /// This keeps directory navigation stable until an operator explicitly
    /// chooses Reload from Disk.
    func parentID(of targetID: String) -> String? {
        for child in children ?? [] {
            if child.id == targetID { return id }
            if let parent = child.parentID(of: targetID) { return parent }
        }
        return nil
    }

    static func scan(url: URL) throws -> ManifestWorkspaceEntry? {
        let rootValues = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isPackageKey, .isDirectoryKey, .isRegularFileKey])
        guard rootValues.isSymbolicLink != true, rootValues.isPackage != true else {
            return nil
        }
        let canonicalRoot = url.resolvingSymlinksInPath().standardizedFileURL.path
        var visited: Set<String> = []
        return try scanNode(url: url, canonicalRoot: canonicalRoot, visitedDirs: &visited, depth: 0)
    }

    private static func isWithinRoot(_ canonicalPath: String, root: String) -> Bool {
        if canonicalPath == root { return true }
        let prefix = root == "/" ? "/" : root + "/"
        return canonicalPath.hasPrefix(prefix)
    }

    private static func scanNode(
        url: URL,
        canonicalRoot: String,
        visitedDirs: inout Set<String>,
        depth: Int
    ) throws -> ManifestWorkspaceEntry? {
        guard depth <= maxScanDepth else { return nil }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isPackageKey, .isDirectoryKey, .isRegularFileKey])
        guard values.isSymbolicLink != true, values.isPackage != true else { return nil }
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard isWithinRoot(canonical, root: canonicalRoot) else { return nil }

        if values.isDirectory == true {
            guard visitedDirs.insert(canonical).inserted else { return nil }
            let manager = FileManager.default
            let children = try manager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .isPackageKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
            let nested = try children.compactMap { child in
                try scanNode(url: child, canonicalRoot: canonicalRoot, visitedDirs: &visitedDirs, depth: depth + 1)
            }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            guard !nested.isEmpty else { return nil }
            return ManifestWorkspaceEntry(url: url, isDirectory: true, children: nested)
        }
        guard values.isRegularFile == true, ["yaml", "yml"].contains(url.pathExtension.lowercased()) else { return nil }
        return ManifestWorkspaceEntry(url: url, isDirectory: false, children: nil)
    }
}

/// A compact diagnostic surface for a batch dry-run. It exposes the exact
/// resource identities Kubernetes returned, rather than reducing a failed or
/// surprising directory selection to an opaque count.
private struct ManifestBatchPreviewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let result: ManifestBatchApplyResult

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Manifest Batch Preview").font(.headline)
                    Text("Kubernetes validated these \(result.items.count) document\(result.items.count == 1 ? "" : "s"); no changes were applied.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            List(result.items, id: \.identity) { document in
                let identity = document.identity
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(identity.kind) · \(identity.namespace ?? "cluster") / \(identity.name)")
                        .font(.body.weight(.medium))
                    Text("\(identity.group.map { "\($0)/" } ?? "")\(identity.version)/\(identity.resource) · \(identity.namespaced ? "namespaced" : "cluster-scoped")")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    if !identity.uid.isEmpty {
                        Text("UID: \(identity.uid)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 3)
            }
            .listStyle(.inset)
        }
        .frame(minWidth: 650, minHeight: 420)
    }
}
