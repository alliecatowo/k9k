import SwiftUI

/// A native counterpart to `kubectl auth can-i`. It intentionally performs a
/// SelfSubjectAccessReview through the selected kubeconfig context rather than
/// trying to infer effective rights from Role and RoleBinding objects.
struct AccessCheckView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let initialType: ResourceType?
    let initialResource: ResourceSummary?
    let prefill: AccessCheckPrefill?
    @State private var typeID: String
    @State private var verb: String
    @State private var namespace: String
    @State private var name: String
    @State private var subresource: String
    @State private var review: AccessReview?
    @State private var checkError: String?
    @State private var isChecking = false

    private static let knownClusterScopedResources: Set<String> = [
        "namespaces", "nodes", "persistentvolumes", "storageclasses",
        "clusterroles", "clusterrolebindings", "customresourcedefinitions",
    ]

    init(initialType: ResourceType?, initialResource: ResourceSummary?, prefill: AccessCheckPrefill? = nil) {
        self.initialType = initialType
        self.initialResource = initialResource
        self.prefill = prefill
        if let prefill, let synthetic = Self.resourceType(fromGVR: prefill.gvr, explicitNamespace: prefill.namespace) {
            _typeID = State(initialValue: synthetic.id)
            _verb = State(initialValue: prefill.verb)
            _namespace = State(initialValue: prefill.namespace)
            _name = State(initialValue: prefill.name)
            _subresource = State(initialValue: prefill.subresource)
        } else {
            _typeID = State(initialValue: initialType?.id ?? "")
            _verb = State(initialValue: "get")
            _namespace = State(initialValue: initialResource?.namespace ?? "")
            _name = State(initialValue: initialResource?.name ?? "")
            _subresource = State(initialValue: "")
        }
    }

    private var availableTypes: [ResourceType] {
        var types = store.discoveredResources
        if let prefill,
           let synthetic = Self.resourceType(fromGVR: prefill.gvr, explicitNamespace: prefill.namespace),
           !types.contains(where: { $0.id == synthetic.id }) {
            types.append(synthetic)
        }
        return types.sorted { $0.kind.localizedStandardCompare($1.kind) == .orderedAscending }
    }

    private var selectedType: ResourceType? {
        availableTypes.first(where: { $0.id == typeID })
    }

    private static func resourceType(fromGVR gvr: String, explicitNamespace: String) -> ResourceType? {
        let parts = gvr.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        switch parts.count {
        case 2:
            let namespaced = !explicitNamespace.isEmpty || !knownClusterScopedResources.contains(parts[1].lowercased())
            return ResourceType(group: "", version: parts[0], resource: parts[1], kind: parts[1].capitalized, namespaced: namespaced, shortNames: [])
        case 3:
            let namespaced = !explicitNamespace.isEmpty || !knownClusterScopedResources.contains(parts[2].lowercased())
            return ResourceType(group: parts[0], version: parts[1], resource: parts[2], kind: parts[2].capitalized, namespaced: namespaced, shortNames: [])
        default:
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Kubernetes Access Check").font(.headline)
                    Text("Uses the active context’s SelfSubjectAccessReview — equivalent to kubectl auth can-i.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()

            Form {
                if let prefill {
                    Section("Suggested Check") {
                        Text(prefill.summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Picker("Resource", selection: $typeID) {
                    ForEach(availableTypes) { type in
                        Text(type.group.isEmpty ? type.kind : "\(type.kind) (\(type.group))").tag(type.id)
                    }
                }
                Picker("Verb", selection: $verb) {
                    ForEach(["get", "list", "watch", "create", "update", "patch", "delete", "deletecollection"], id: \.self) { Text($0).tag($0) }
                }
                if selectedType?.namespaced == true {
                    TextField("Namespace (optional)", text: $namespace)
                    TextField("Resource name (optional)", text: $name)
                } else {
                    TextField("Resource name (optional)", text: $name)
                }
                TextField("Subresource (optional)", text: $subresource)

                Section("Result") {
                    if isChecking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Evaluating access with Kubernetes…")
                                .foregroundStyle(.secondary)
                        }
                    } else if let checkError {
                        Label("Access Check Unavailable", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(checkError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let review {
                        Label(review.allowed ? "Allowed" : "Not allowed", systemImage: review.allowed ? "checkmark.shield.fill" : "xmark.shield.fill")
                            .foregroundStyle(review.allowed ? Color.green : Color.red)
                        if let reason = review.reason, !reason.isEmpty { Text(reason).font(.caption).foregroundStyle(.secondary) }
                        if let evaluationError = review.evaluationError, !evaluationError.isEmpty { Text(evaluationError).font(.caption).foregroundStyle(.red) }
                    } else {
                        Text("Run a check to ask the API server about this context’s active identity.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal)

            Divider()
            HStack {
                Text("No resource is read or changed by this check.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Check Access") { check() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedType == nil || isChecking)
            }
            .padding()
        }
        .frame(minWidth: 680, minHeight: 510)
        .onChange(of: typeID) { _, _ in
            if selectedType?.namespaced != true { namespace = "" }
            review = nil
            checkError = nil
        }
        .task {
            if let prefill, let match = availableTypes.first(where: { $0.gvr.caseInsensitiveCompare(prefill.gvr) == .orderedSame }) {
                typeID = match.id
            }
            if prefill != nil, selectedType != nil {
                await performCheck()
            }
        }
    }

    private func check() {
        Task { await performCheck() }
    }

    private func performCheck() async {
        guard let selectedType else { return }
        isChecking = true
        review = nil
        checkError = nil
        defer { isChecking = false }
        switch await store.evaluateAccess(
            verb: verb,
            type: selectedType,
            namespace: namespace,
            name: name,
            subresource: subresource
        ) {
        case let .success(result):
            review = result
        case let .failure(error):
            checkError = error.localizedDescription
        }
    }
}
