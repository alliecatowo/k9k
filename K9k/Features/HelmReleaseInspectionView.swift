import SwiftUI

/// Inspection and lifecycle management sheet for one Helm v3 Secret-backed
/// revision. Starts with non-sensitive `Chart.yaml` metadata; rendering
/// manifests, `NOTES.txt`, or configured values requires an explicit visible
/// acknowledgement, and mutating lifecycle actions enforce Read-only Mode.
struct HelmReleaseInspectionView: View {
    let release: String
    let namespace: String
    let revision: HelmReleaseRevision
    /// The newest valid revision observed in the history sheet. Updated from
    /// fresh `helm.history` calls after rollback, upgrade, or uninstall.
    let currentRevision: HelmReleaseRevision?
    var onMutated: (() -> Void)? = nil

    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var activeCurrentRevision: HelmReleaseRevision?
    @State private var inspection: HelmReleaseInspection?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var sensitiveAcknowledged = false
    @State private var rollbackConfirmationPresented = false
    @State private var uninstallConfirmationPresented = false
    @State private var upgradePresented = false
    @State private var isActing = false
    @State private var lifecycleMessage: String?
    @State private var copiedSectionTitle: String?
    @State private var copyResetTask: Task<Void, Never>?

    private var effectiveCurrentRevision: HelmReleaseRevision? {
        activeCurrentRevision ?? currentRevision
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && inspection == nil {
                    ProgressView("Loading Helm release metadata…")
                } else if let inspection {
                    inspectionForm(inspection)
                } else if let errorMessage {
                    ContentUnavailableView {
                        Label("Helm Release Unavailable", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button("Try Again") {
                            Task { await load(includeSensitive: false) }
                        }
                    }
                } else {
                    ContentUnavailableView("Helm Release Unavailable", systemImage: "shippingbox")
                }
            }
            .navigationTitle("\(release) · Revision \(revision.revision)")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            Task { await load(includeSensitive: inspection?.sensitive != nil) }
                        } label: {
                            Label("Refresh Helm release", systemImage: "arrow.clockwise")
                        }
                        if canRollback {
                            Divider()
                            Button("Roll Back to Revision \(revision.revision)…", systemImage: "arrow.uturn.backward") {
                                rollbackConfirmationPresented = true
                            }
                            .disabled(isActing || store.isReadOnly)
                        }
                        if canUninstall {
                            Divider()
                            Button("Upgrade Release…", systemImage: "arrow.up.circle") {
                                upgradePresented = true
                            }
                            .disabled(isActing || store.isReadOnly)
                            Button("Uninstall Release…", systemImage: "trash", role: .destructive) {
                                uninstallConfirmationPresented = true
                            }
                            .disabled(isActing || store.isReadOnly)
                        }
                    } label: {
                        Label("Helm release actions", systemImage: "ellipsis.circle")
                    }
                    .disabled(isLoading || isActing)
                    .help(store.isReadOnly ? "Mutating Helm actions are disabled in Read-only Mode" : "Helm release actions")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isActing)
                }
            }
        }
        .frame(minWidth: 620, idealWidth: 800, minHeight: 560, idealHeight: 720)
        .interactiveDismissDisabled(isActing)
        .onAppear {
            if activeCurrentRevision == nil {
                activeCurrentRevision = currentRevision
            }
        }
        .task(id: revision.id) { await load(includeSensitive: false) }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .confirmationDialog(
            "Roll Back \(release) to Revision \(revision.revision)?",
            isPresented: $rollbackConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Roll Back", role: .destructive) {
                Task { await rollback() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Helm will create a new release revision using revision \(revision.revision). Hooks remain enabled; K9k will not wait for workload readiness.")
        }
        .sheet(isPresented: $uninstallConfirmationPresented) {
            HelmUninstallConfirmationSheet(release: release) { confirmationText in
                uninstallConfirmationPresented = false
                Task { await uninstall(confirmationText: confirmationText) }
            }
        }
        .sheet(isPresented: $upgradePresented) {
            if let current = effectiveCurrentRevision {
                HelmUpgradeView(
                    release: release,
                    namespace: namespace,
                    currentRevision: current,
                    onUpgraded: {
                        onMutated?()
                        Task {
                            await refreshCurrentRevision()
                            await load(includeSensitive: inspection?.sensitive != nil)
                        }
                    }
                )
            }
        }
    }

    @ViewBuilder private func inspectionForm(_ inspection: HelmReleaseInspection) -> some View {
        Form {
            if store.isReadOnly {
                Section {
                    Label("Read-only Mode is enabled. Rollback, upgrade, and uninstall actions are disabled.", systemImage: "lock.fill")
                        .foregroundStyle(.orange)
                }
            }
            if let errorMessage {
                Section("Action Error") {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
            if let lifecycleMessage {
                Section("Lifecycle") {
                    Label(lifecycleMessage, systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                }
            }
            if isActing {
                Section {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Applying Helm lifecycle action…")
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    }
                }
            }
            Section("Release") {
                LabeledContent("Namespace", value: inspection.namespace)
                LabeledContent("Revision", value: String(inspection.revision.revision))
                LabeledContent("Status", value: inspection.revision.status.capitalized)
                LabeledContent("Storage", value: inspection.revision.storageName)
            }

            Section("Chart") {
                LabeledContent("Name", value: inspection.chart.name)
                LabeledContent("Version", value: inspection.chart.version)
                optionalContent("App version", inspection.chart.appVersion)
                optionalContent("API version", inspection.chart.apiVersion)
                optionalContent("Type", inspection.chart.type)
                optionalContent("Kubernetes", inspection.chart.kubeVersion)
                if inspection.chart.deprecated {
                    LabeledContent("Status", value: "Deprecated")
                }
                optionalContent("Description", inspection.chart.description)
                if !inspection.chart.sources.isEmpty {
                    LabeledContent("Sources", value: inspection.chart.sources.joined(separator: ", "))
                        .textSelection(.enabled)
                }
                if !inspection.chart.keywords.isEmpty {
                    LabeledContent("Keywords", value: inspection.chart.keywords.joined(separator: ", "))
                }
            }

            if inspection.sensitiveContentAvailable {
                sensitiveDisclosure(inspection)
            }

            if let sensitive = inspection.sensitive {
                sensitiveSourceSection("Rendered Manifest", source: sensitive.manifest, language: .yaml, truncated: sensitive.manifestTruncated)
                sensitiveSourceSection("Release Notes", source: sensitive.notes, language: .plain, truncated: sensitive.notesTruncated)
                sensitiveSourceSection("Configured Values", source: sensitive.valuesJSON, language: .json, truncated: sensitive.valuesTruncated)
            }
        }
        .formStyle(.grouped)
    }

    private var canRollback: Bool {
        guard let current = effectiveCurrentRevision else { return false }
        return revision.revision > 0 && revision.revision < current.revision && isMutableLifecycleStatus(current.status)
    }

    private var canUninstall: Bool {
        guard let current = effectiveCurrentRevision else { return false }
        return revision.id == current.id && isMutableLifecycleStatus(current.status)
    }

    private func isMutableLifecycleStatus(_ status: String) -> Bool {
        !["uninstalled", "uninstalling", "pending-install", "pending-upgrade", "pending-rollback"].contains(status.lowercased())
    }

    @ViewBuilder private func optionalContent(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            LabeledContent(label, value: value).textSelection(.enabled)
        }
    }

    @ViewBuilder private func sensitiveDisclosure(_ inspection: HelmReleaseInspection) -> some View {
        Section("Sensitive Content") {
            if let sensitive = inspection.sensitive {
                Label(sensitive.warning, systemImage: "exclamationmark.shield")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Sensitive Helm content is displayed. \(sensitive.warning)")
            } else {
                Text("Rendered manifests, NOTES.txt, and configured values can contain credentials, tokens, endpoints, or other production-sensitive data.")
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                Toggle("I understand this may reveal sensitive production content", isOn: $sensitiveAcknowledged)
                    .toggleStyle(.switch)
                Button("Reveal Manifest, Notes, and Values") {
                    Task { await load(includeSensitive: true) }
                }
                .disabled(!sensitiveAcknowledged || isLoading)
                .accessibilityHint("Requires acknowledgement before requesting potentially sensitive Helm release content")
            }
        }
    }

    @ViewBuilder private func sensitiveSourceSection(_ title: String, source: String?, language: SyntaxHighlightedTextView.Language, truncated: Bool) -> some View {
        if let source, !source.isEmpty {
            Section(title) {
                HStack {
                    Text("Sensitive")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button {
                        copy(source, title: title)
                    } label: {
                        if copiedSectionTitle == title {
                            Label("Copied", systemImage: "checkmark")
                        } else {
                            Text("Copy")
                        }
                    }
                    .controlSize(.small)
                    .accessibilityHint("Copies \(title) using concealed and transient pasteboard flags")
                }
                if truncated {
                    Text("This field was truncated to keep the inspection responsive. Copying returns the displayed portion only.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                SyntaxHighlightedTextView(
                    source: source,
                    language: language,
                    accessibilityLabel: "Sensitive \(title)"
                )
                .frame(minHeight: 220, idealHeight: 300, maxHeight: 420)
            }
        }
    }

    private func refreshCurrentRevision() async {
        if let history = try? await store.fetchHelmHistory(namespace: namespace, release: release) {
            activeCurrentRevision = history.revisions.first(where: { $0.revision > 0 })
        }
    }

    private func load(includeSensitive: Bool) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            inspection = try await store.inspectHelmRelease(
                namespace: namespace,
                release: release,
                storageName: revision.storageName,
                revision: revision.revision,
                includeSensitive: includeSensitive,
                acknowledgeSensitive: sensitiveAcknowledged
            )
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "K9k could not inspect this Helm revision: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
        }
    }

    private func rollback() async {
        guard let current = effectiveCurrentRevision, !store.isReadOnly else { return }
        isActing = true
        errorMessage = nil
        defer { isActing = false }
        do {
            try await store.rollbackHelmRelease(
                namespace: namespace,
                release: release,
                targetStorageName: revision.storageName,
                targetRevision: revision.revision,
                expectedStorageName: current.storageName,
                expectedRevision: current.revision
            )
            lifecycleMessage = "Rollback started through Helm. Watch the resource browser for rollout status."
            await refreshCurrentRevision()
            onMutated?()
            await load(includeSensitive: inspection?.sensitive != nil)
        } catch {
            errorMessage = "K9k could not roll back this Helm release: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
        }
    }

    private func uninstall(confirmationText: String) async {
        guard let current = effectiveCurrentRevision, !store.isReadOnly else { return }
        isActing = true
        errorMessage = nil
        defer { isActing = false }
        do {
            try await store.uninstallHelmRelease(
                namespace: namespace,
                release: release,
                expectedStorageName: current.storageName,
                expectedRevision: current.revision,
                confirmationText: confirmationText
            )
            lifecycleMessage = "Uninstall started through Helm. Release history is retained."
            await refreshCurrentRevision()
            onMutated?()
            await load(includeSensitive: inspection?.sensitive != nil)
        } catch {
            errorMessage = "K9k could not uninstall this Helm release: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
        }
    }

    private func copy(_ source: String, title: String) {
        SensitivePasteboard.copy(source, concealed: true)
        copiedSectionTitle = title
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedSectionTitle = nil
            copyResetTask = nil
        }
    }
}

private struct HelmUninstallConfirmationSheet: View {
    let release: String
    let confirm: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var confirmationText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("This runs Helm's uninstall lifecycle, including chart hooks. K9k preserves Helm release history but Kubernetes resources owned by the release will be deleted.")
                        .foregroundStyle(.secondary)
                }
                Section("Confirm") {
                    TextField("Release name", text: $confirmationText, prompt: Text(release))
                        .textFieldStyle(.roundedBorder)
                    Text("Type \(release) to enable uninstall.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Uninstall \(release)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Uninstall", role: .destructive) {
                        confirm(confirmationText)
                    }
                    .disabled(confirmationText.trimmingCharacters(in: .whitespacesAndNewlines) != release)
                }
            }
        }
        .frame(minWidth: 460, idealWidth: 520, minHeight: 250)
    }
}
