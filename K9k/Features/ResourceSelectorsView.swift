import SwiftUI

/// A native front end for Kubernetes list selectors. Both strings are sent to
/// the API server unchanged so Kubernetes remains the syntax authority; this
/// view deliberately does not attempt to emulate kubectl's selector parser.
struct ResourceSelectorsView: View {
    private enum FocusField: Hashable {
        case labelSelector
        case fieldSelector
        case savedQueryName
    }

    @Environment(ClusterStore.self) private var store
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Binding var isPresented: Bool
    @State private var labelSelector = ""
    @State private var fieldSelector = ""
    @State private var savedQueryName = ""
    @FocusState private var focusedField: FocusField?

    private var secondaryTextColor: Color {
        colorSchemeContrast == .increased ? .primary : .secondary
    }

    private var hasDraftSelectors: Bool {
        !labelSelector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !fieldSelector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Kubernetes Selectors")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("selectors.title")
                Spacer()
            }
            .padding([.top, .horizontal])
            .padding(.bottom, 10)
            Divider()

            Form {
                Section {
                    if let contextName = store.selectedContext?.name, !contextName.isEmpty {
                        LabeledContent("Context", value: contextName)
                            .accessibilityIdentifier("selectors.currentContext")
                    }
                    LabeledContent("Type", value: store.selectedResourceType?.kind ?? "No resource selected")
                        .accessibilityIdentifier("selectors.currentType")
                    LabeledContent("Namespace", value: store.selectedNamespace)
                        .accessibilityIdentifier("selectors.currentNamespace")
                } header: {
                    Text("Current resource")
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("selectors.section.currentResource")
                }

                Section {
                    TextField("Label selector", text: $labelSelector, prompt: Text("e.g. app.kubernetes.io/name=api"))
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .labelSelector)
                        .accessibilityLabel("Kubernetes label selector")
                        .accessibilityHint("Filters the resource list and live watch by Kubernetes labels, for example app.kubernetes.io/name=api")
                        .accessibilityIdentifier("selectors.labelField")
                    TextField("Field selector", text: $fieldSelector, prompt: Text("e.g. status.phase=Running"))
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .fieldSelector)
                        .accessibilityLabel("Kubernetes field selector")
                        .accessibilityHint("Filters the resource list and live watch by API server fields, for example status.phase=Running")
                        .accessibilityIdentifier("selectors.fieldField")
                    Text("Selectors narrow both the initial list and the live watch. Kubernetes validates their syntax and reports any unsupported field.")
                        .font(.caption)
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    Text("Kubernetes selectors")
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("selectors.section.selectors")
                }

                Section {
                    if store.savedQueries(for: store.selectedResourceType).isEmpty {
                        Text("Save a useful production or staging scope here. Saved queries are local to this Kubernetes context.")
                            .font(.caption)
                            .foregroundStyle(secondaryTextColor)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("selectors.savedQueriesEmpty")
                    } else {
                        ForEach(store.savedQueries(for: store.selectedResourceType)) { query in
                            HStack {
                                Button {
                                    Task {
                                        await store.applySavedSelectorQuery(query)
                                        dismissSheet()
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(query.name)
                                        Text(query.detail)
                                            .font(.caption)
                                            .foregroundStyle(secondaryTextColor)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("Apply saved query \(query.name)")
                                .accessibilityValue(query.detail)
                                .accessibilityHint("Applies this saved namespace and selector scope and reloads resources")
                                .accessibilityIdentifier("selectors.savedQuery.\(query.id.uuidString)")
                                Spacer()
                                Button("Delete", role: .destructive) { store.removeSavedSelectorQuery(query) }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Delete saved query \(query.name)")
                                    .accessibilityHint("Removes this saved query from local preferences for this context")
                                    .accessibilityIdentifier("selectors.deleteSavedQuery.\(query.id.uuidString)")
                            }
                        }
                    }
                    HStack {
                        TextField("Saved query name", text: $savedQueryName, prompt: Text("e.g. Production API pods"))
                            .textFieldStyle(.roundedBorder)
                            .focused($focusedField, equals: .savedQueryName)
                            .accessibilityLabel("Saved query name")
                            .accessibilityHint("Name for saving the current resource type, namespace, and selectors locally for this context")
                            .accessibilityIdentifier("selectors.savedQueryNameField")
                        Button("Save Current") {
                            store.saveSelectorQuery(
                                named: savedQueryName,
                                labelSelector: labelSelector.trimmingCharacters(in: .whitespacesAndNewlines),
                                fieldSelector: fieldSelector.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            savedQueryName = ""
                        }
                        .disabled(savedQueryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.selectedResourceType == nil)
                        .accessibilityHint("Saves the current label and field selectors locally for the active Kubernetes context")
                        .accessibilityIdentifier("selectors.saveQueryButton")
                    }
                } header: {
                    Text("Saved queries")
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("selectors.section.savedQueries")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Clear") {
                    labelSelector = ""
                    fieldSelector = ""
                }
                .disabled(!hasDraftSelectors)
                .accessibilityLabel("Clear selectors")
                .accessibilityHint("Clears both label and field selector inputs")
                .accessibilityIdentifier("selectors.clearButton")
                Spacer()
                Button("Cancel") { dismissSheet() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("Closes Kubernetes Selectors without changing active filters")
                    .accessibilityIdentifier("selectors.cancelButton")
                Button("Apply") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.selectedResourceType == nil)
                    .accessibilityLabel("Apply selectors")
                    .accessibilityHint("Applies these label and field selectors to the resource list and live watch")
                    .accessibilityIdentifier("selectors.applyButton")
            }
            .padding()
        }
        .frame(minWidth: 480, idealWidth: 560, minHeight: 420, idealHeight: 480)
        .onAppear {
            labelSelector = store.labelSelector
            fieldSelector = store.fieldSelector
            focusedField = .labelSelector
        }
    }

    private func dismissSheet() {
        if accessibilityReduceMotion {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                isPresented = false
            }
        } else {
            isPresented = false
        }
    }

    private func apply() {
        store.labelSelector = labelSelector.trimmingCharacters(in: .whitespacesAndNewlines)
        store.fieldSelector = fieldSelector.trimmingCharacters(in: .whitespacesAndNewlines)
        store.pinSelectorsToCurrentResource()
        dismissSheet()
        Task { await store.loadResources() }
    }
}
