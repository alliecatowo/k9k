import SwiftUI

/// Directed edge filter separating outgoing vs incoming Kubernetes
/// relationships so a Pod using a ConfigMap never lists the Pod under "Uses".
enum RelationshipDirectionFilter {
    enum Direction {
        case outgoing
        case incoming
    }

    static func edges(in graph: RelationshipGraph, relations: Set<String>, direction: Direction) -> [RelationshipEdge] {
        graph.edges.filter { edge in
            guard relations.contains(edge.relation) else { return false }
            switch direction {
            case .outgoing: return edge.from == graph.rootID
            case .incoming: return edge.to == graph.rootID
            }
        }
    }
}

/// A native, navigable XRay. Holds its snapshot sheet-locally so opening XRay
/// on a different resource never flashes stale topology from a prior sheet.
struct RelationshipGraphView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let resource: ResourceSummary
    let type: ResourceType

    @State private var graph: RelationshipGraph?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var isOpening = false
    @State private var autoRefreshEnabled = false
    @State private var lastRefresh: Date?
    @State private var loadGeneration = 0

    var body: some View {
        let secondary = ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Relationships").font(.headline)
                    Text("XRay for \(resource.kind) / \(resource.name)")
                        .font(.caption)
                        .foregroundStyle(secondary)
                }
                Spacer()
                if let lastRefresh {
                    Text(lastRefresh, style: .relative)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(secondary)
                }
                Toggle("Auto-refresh", isOn: $autoRefreshEnabled)
                    .toggleStyle(.checkbox)
                    .help("While this XRay sheet is open, re-read the bounded topology every 20 seconds. No background watch continues after closing the sheet.")
                Button("Refresh") { Task { await refreshTopology() } }
                    .disabled(isLoading)
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()

            if let loadError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Retry") { Task { await refreshTopology() } }
                        .controlSize(.small)
                        .disabled(isLoading)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.08))
                Divider()
            }

            Group {
                if isLoading && graph == nil {
                    ProgressView("Reading Kubernetes relationships…")
                } else if let graph {
                    relationshipList(graph)
                } else {
                    ContentUnavailableView(
                        "No Relationship Snapshot",
                        systemImage: "scope",
                        description: Text("Refresh to read ownership, selectors, routes, and declared references.")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, minHeight: 500)
        .onChange(of: "\(store.selectedContext?.id ?? "")|\(resource.id)") { _, _ in
            graph = nil
            loadError = nil
            lastRefresh = nil
            loadGeneration &+= 1
        }
        .task(id: refreshTaskID) {
            guard autoRefreshEnabled else { return }
            await refreshTopology()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: FeatureLimits.relationshipRefreshInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await refreshTopology()
            }
        }
    }

    private var refreshTaskID: String { "\(store.selectedContext?.id ?? "")-\(resource.id)-\(autoRefreshEnabled)" }

    private func refreshTopology() async {
        loadGeneration &+= 1
        let expectedGeneration = loadGeneration
        isLoading = true
        loadError = nil
        defer {
            if expectedGeneration == loadGeneration {
                isLoading = false
            }
        }
        do {
            let loaded = try await store.fetchRelationships(for: resource, type: type)
            guard !Task.isCancelled, expectedGeneration == loadGeneration else { return }
            graph = loaded
            lastRefresh = .now
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, expectedGeneration == loadGeneration else { return }
            loadError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
        }
    }

    @ViewBuilder
    private func relationshipList(_ graph: RelationshipGraph) -> some View {
        List {
            if let root = graph.root {
                Section("Selected Resource") { nodeRow(root, relation: nil) }
            }
            topologySection(graph)
            relationshipSection("Owned by", relations: ["owner", "owns"], direction: .incoming, graph: graph)
            relationshipSection("Owns", relations: ["owner", "owns"], direction: .outgoing, graph: graph)
            relationshipSection("Selects", relations: ["selects"], direction: .outgoing, graph: graph)
            relationshipSection("Selected by", relations: ["selects"], direction: .incoming, graph: graph)
            relationshipSection("Routes to", relations: ["routes"], direction: .outgoing, graph: graph)
            relationshipSection("Routed by", relations: ["routes"], direction: .incoming, graph: graph)
            relationshipSection("Uses", relations: ["uses"], direction: .outgoing, graph: graph)
            relationshipSection("Used by", relations: ["uses"], direction: .incoming, graph: graph)
            if !graph.warnings.isEmpty {
                Section(graph.truncated ? "Bounded Snapshot" : "Partial Snapshot") {
                    if graph.truncated {
                        Label("XRay stopped after \(graph.maxDepth) relationship hops or a safety limit.", systemImage: "scope")
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    }
                    ForEach(Array(graph.warnings.enumerated()), id: \.offset) { _, warning in
                        Label(SensitiveMetadataRedactor.redactText(warning), systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func relationshipSection(
        _ title: String,
        relations: Set<String>,
        direction: RelationshipDirectionFilter.Direction,
        graph: RelationshipGraph
    ) -> some View {
        let edges = RelationshipDirectionFilter.edges(in: graph, relations: relations, direction: direction)
        if !edges.isEmpty {
            Section(title) {
                ForEach(edges) { edge in
                    let targetID = direction == .outgoing ? edge.to : edge.from
                    if let node = graph.node(id: targetID) {
                        nodeRow(node, relation: edge.relation)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func topologySection(_ graph: RelationshipGraph) -> some View {
        let secondary = ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast)
        if !graph.edges.isEmpty {
            Section("Topology · \(graph.nodes.count) resources") {
                ForEach(graph.edges) { edge in
                    if let source = graph.node(id: edge.from), let destination = graph.node(id: edge.to) {
                        HStack(spacing: 8) {
                            topologyEndpoint(source)
                            Image(systemName: "arrow.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(secondary)
                                .accessibilityHidden(true)
                            Text(edge.relation)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(secondary)
                                .frame(minWidth: 44)
                            Image(systemName: "arrow.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(secondary)
                                .accessibilityHidden(true)
                            topologyEndpoint(destination)
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("\(source.kind) \(source.name) \(edge.relation) \(destination.kind) \(destination.name)")
                    }
                }
            }
        }
    }

    private func openNode(_ node: RelationshipNode) {
        guard node.resolved, !isOpening else { return }
        isOpening = true
        Task {
            defer { isOpening = false }
            if await store.openRelationshipNode(node) {
                dismiss()
            } else if let error = store.errorMessage {
                loadError = SensitiveMetadataRedactor.redactText(error)
                store.errorMessage = nil
            }
        }
    }

    private func topologyEndpoint(_ node: RelationshipNode) -> some View {
        Button { openNode(node) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(node.name).lineLimit(1)
                Text(node.kind)
                    .font(.caption2)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .disabled(!node.resolved || isOpening)
        .accessibilityLabel("Open \(node.kind) \(node.name)")
        .help(node.resolved ? "Open \(node.kind)/\(node.name) in the resource browser" : "This reference could not be resolved with the active Kubernetes identity")
    }

    private func nodeRow(_ node: RelationshipNode, relation: String?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ResourceStatusStyle.symbolName(forKind: node.kind))
                .frame(width: 22)
                .foregroundStyle(node.resolved ? Color.accentColor : ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(node.title).fontWeight(.medium)
                Text(node.subtitle)
                    .font(.caption)
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
            }
            Spacer()
            if let relation {
                Text(relation)
                    .font(.caption)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
            }
            if relation != nil {
                Button("Open") { openNode(node) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!node.resolved || isOpening)
                    .accessibilityLabel("Open \(node.kind) \(node.name)")
                    .help(node.resolved ? "Open \(node.kind)/\(node.name) in the resource browser" : "This relationship could not be resolved with the active Kubernetes identity")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(relation ?? "selected") \(node.kind) \(node.name)")
    }
}
