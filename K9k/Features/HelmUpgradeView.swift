import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A local, packaged-chart Helm upgrade flow. K9k deliberately receives chart
/// bytes through the user-selected file panel instead of handing a filesystem
/// path to the helper; the helper accepts only bounded `.tgz` archive bytes.
struct HelmUpgradeView: View {
    let release: String
    let namespace: String
    let currentRevision: HelmReleaseRevision
    var onUpgraded: (() -> Void)? = nil

    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var chartArchive: Data?
    @State private var chartFilename: String?
    @State private var valuesYAML = ""
    @State private var valuesMode = "reset"
    @State private var sensitiveAcknowledged = false
    @State private var plan: HelmUpgradePlan?
    @State private var isPlanning = false
    @State private var isUpgrading = false
    @State private var upgradeConfirmationPresented = false
    @State private var repositorySourcesPresented = false
    @State private var errorMessage: String?
    @State private var copiedField: String?
    @State private var copyResetTask: Task<Void, Never>?

    private var valuesTooLarge: Bool {
        valuesYAML.utf8.count > FeatureLimits.maxHelmValuesBytes
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if store.isReadOnly {
                    banner(icon: "lock.fill", color: .orange, text: "Read-only Mode blocks planning and executing Helm upgrades.")
                }
                if let errorMessage {
                    banner(icon: "exclamationmark.triangle.fill", color: .red, text: errorMessage)
                }
                Form {
                    sourceSection
                    valuesSection
                    planSection
                }
                .formStyle(.grouped)
            }
            .navigationTitle("Upgrade \(release)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(isPlanning || isUpgrading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Plan Upgrade") {
                        Task { await makePlan() }
                    }
                    .disabled(store.isReadOnly || chartArchive == nil || !sensitiveAcknowledged || valuesTooLarge || isPlanning || isUpgrading)
                    .help("Render a server-side dry-run before a Helm upgrade")
                }
            }
        }
        .frame(minWidth: 680, idealWidth: 860, minHeight: 620, idealHeight: 780)
        .interactiveDismissDisabled(isPlanning || isUpgrading)
        .onChange(of: valuesYAML) { _, _ in plan = nil }
        .onChange(of: valuesMode) { _, _ in plan = nil }
        .onChange(of: sensitiveAcknowledged) { _, _ in plan = nil }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .confirmationDialog("Upgrade \(release) to \(plan?.chartName ?? "this chart")?", isPresented: $upgradeConfirmationPresented, titleVisibility: .visible) {
            Button("Upgrade", role: .destructive) {
                Task { await upgrade() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Helm will create a new release revision from the exact chart and values shown in this plan. Hooks remain enabled; K9k will not wait for workload readiness.")
        }
        .sheet(isPresented: $repositorySourcesPresented) {
            HelmRepositorySourcesView()
        }
    }

    private func banner(icon: String, color: Color, text: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(color == .red ? .red : .primary)
                    .textSelection(.enabled)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(color.opacity(0.08))
            Divider()
        }
    }

    private var sourceSection: some View {
        Section("Packaged Chart") {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(chartFilename ?? "No chart selected")
                    Text("Only a local, user-selected `.tgz` chart is accepted. Repository, OCI, and Helm credential-store sources are intentionally not used here.")
                        .font(.caption)
                        .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                }
                Spacer()
                Button("Choose Chart…") { chooseChart() }
                    .disabled(isPlanning || isUpgrading)
            }
            Button("Inspect Repository Sources…") { repositorySourcesPresented = true }
                .disabled(isPlanning || isUpgrading)
            if let chartArchive {
                LabeledContent("Archive size", value: ByteCountFormatter.string(fromByteCount: Int64(chartArchive.count), countStyle: .file))
            }
        }
    }

    private var valuesSection: some View {
        Section("Values") {
            Picker("Value strategy", selection: $valuesMode) {
                Text("Reset to chart defaults").tag("reset")
                Text("Reuse current values").tag("reuse")
                Text("Reset, then reuse current").tag("reset-then-reuse")
            }
            .disabled(isPlanning || isUpgrading || store.isReadOnly)
            Text("Reset is the predictable default. Reuse options ask Helm to merge the stored release values with this chart and the YAML below.")
                .font(.caption)
                .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
            SyntaxHighlightingEditor(
                source: $valuesYAML,
                language: .yaml,
                isEditable: !(isPlanning || isUpgrading || store.isReadOnly),
                accessibilityLabel: "Helm values.yaml overrides"
            )
            .frame(minHeight: 150, idealHeight: 200)
            .overlay { RoundedRectangle(cornerRadius: 6).stroke(.quaternary) }
            if valuesTooLarge {
                Text("Values YAML exceeds the \(FeatureLimits.maxHelmValuesBytes / 1024) KiB limit.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Toggle("I understand the values and rendered upgrade plan can reveal sensitive production data", isOn: $sensitiveAcknowledged)
                .disabled(isPlanning || isUpgrading)
        }
    }

    @ViewBuilder private var planSection: some View {
        Section("Server-side Plan") {
            if isPlanning {
                ProgressView("Rendering Helm upgrade plan…")
            } else if let plan, sensitiveAcknowledged {
                LabeledContent("Chart", value: "\(plan.chartName) \(plan.chartVersion)")
                LabeledContent("Next revision", value: String(plan.nextRevision))
                LabeledContent("Value strategy", value: plan.valuesMode)
                HStack {
                    Text("Sensitive rendered manifest — review this exact plan before upgrading.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    copyButton("Copy Manifest", field: "manifest", value: plan.manifest)
                }
                SyntaxHighlightedTextView(
                    source: plan.manifest,
                    language: .yaml,
                    accessibilityLabel: "Rendered Helm upgrade manifest"
                )
                .frame(minHeight: 210, idealHeight: 300, maxHeight: 400)
                if let notes = plan.notes, !notes.isEmpty {
                    HStack {
                        Text("Release Notes")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        Spacer()
                        copyButton("Copy Notes", field: "notes", value: notes)
                    }
                    Text(notes).textSelection(.enabled)
                }
                Button("Upgrade This Planned Release…", role: .destructive) {
                    upgradeConfirmationPresented = true
                }
                .disabled(isUpgrading || store.isReadOnly)
            } else {
                Text("Select a packaged chart, set values, acknowledge sensitive output, then render a server-side dry-run. Any source/value change requires a new plan.")
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
            }
        }
    }

    private func copyButton(_ label: String, field: String, value: String) -> some View {
        Button {
            SensitivePasteboard.copy(value, concealed: true)
            copiedField = field
            copyResetTask?.cancel()
            copyResetTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                copiedField = nil
                copyResetTask = nil
            }
        } label: {
            if copiedField == field {
                Label("Copied", systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
        .controlSize(.small)
    }

    private func chooseChart() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.gzip]
        if store.isDisposableOnly {
            panel.directoryURL = FileManager.default.temporaryDirectory
        }
        Task { @MainActor in
            let response = await panel.begin()
            guard response == .OK, let url = panel.url else { return }
            let acquired = url.startAccessingSecurityScopedResource()
            defer {
                if acquired { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try BoundedFileReader.readRegularFile(at: url, maxBytes: FeatureLimits.maxHelmChartBytes)
                guard !data.isEmpty else {
                    throw CoreError(code: "chartEmpty", message: "Packaged charts must be between 1 byte and 8 MiB.")
                }
                chartArchive = data
                chartFilename = url.lastPathComponent
                plan = nil
                errorMessage = nil
            } catch {
                errorMessage = "K9k could not read that packaged chart: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
            }
        }
    }

    private func makePlan() async {
        guard chartArchive != nil, !store.isReadOnly, !valuesTooLarge else { return }
        isPlanning = true
        plan = nil
        errorMessage = nil
        defer { isPlanning = false }
        do {
            plan = try await store.planHelmUpgrade(parameters: parameters(planDigest: nil, confirm: nil))
        } catch {
            errorMessage = "K9k could not render this Helm upgrade plan: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
        }
    }

    private func upgrade() async {
        guard let plan, !store.isReadOnly else { return }
        isUpgrading = true
        errorMessage = nil
        defer { isUpgrading = false }
        do {
            try await store.upgradeHelmRelease(parameters: parameters(planDigest: plan.planDigest, confirm: true))
            onUpgraded?()
            dismiss()
        } catch {
            errorMessage = "K9k could not start this Helm upgrade: \(SensitiveMetadataRedactor.redactText(error.localizedDescription))"
        }
    }

    private func parameters(planDigest: String?, confirm: Bool?) -> JSONValue {
        var result: [String: JSONValue] = [
            "namespace": .string(namespace),
            "release": .string(release),
            "expectedStorageName": .string(currentRevision.storageName),
            "expectedRevision": .number(Double(currentRevision.revision)),
            "chartArchiveBase64": .string(chartArchive?.base64EncodedString() ?? ""),
            "valuesYAML": .string(valuesYAML),
            "valuesMode": .string(valuesMode),
            "acknowledgeSensitive": .bool(sensitiveAcknowledged),
        ]
        if let planDigest { result["planDigest"] = .string(planDigest) }
        if let confirm { result["confirm"] = .bool(confirm) }
        return .object(result)
    }
}
