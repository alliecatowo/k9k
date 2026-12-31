import Foundation

extension ClusterStore {
    func loadK9sConfig(refreshResources: Bool = true) async {
        do {
            let config = try decode((try await client.request("config.summary")).result, as: K9sConfigSummary.self)
            k9sConfig = config
            k9sAliases = config.aliases
            if refreshResources, selectedResourceType != nil { await loadResources() }
        } catch {
            k9sConfig = nil
            k9sAliases = []
        }
    }

    func loadK9sConfigDocument(named name: String) async {
        do { k9sConfigDocument = try await fetchK9sConfigDocument(named: name) }
        catch { k9sConfigDocument = nil; errorMessage = error.localizedDescription }
    }

    func fetchK9sConfigDocument(named name: String) async throws -> K9sConfigDocument {
        let document = try decode(
            (try await client.request("config.document", parameters: .object(["name": .string(name)])).result),
            as: K9sConfigDocument.self
        )
        k9sConfigDocument = document
        return document
    }

    func saveK9sConfigDocument(_ document: K9sConfigDocument, content: String) async -> Bool {
        do {
            _ = try await writeK9sConfigDocument(document, content: content)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func writeK9sConfigDocument(_ document: K9sConfigDocument, content: String) async throws -> K9sConfigDocument {
        guard !isReadOnly else {
            throw CoreError(code: "read_only", message: "Disable Read-only Mode before editing K9s configuration files.")
        }
        let result = try decode(
            (try await client.request(
                "config.write",
                parameters: .object([
                    "name": .string(document.name),
                    "expectedSHA256": .string(document.sha256),
                    "content": .string(content),
                    "confirm": .bool(true),
                ])
            )).result,
            as: K9sConfigDocument.self
        )
        k9sConfigDocument = result
        await loadK9sConfig()
        return result
    }

    func customJumps(for type: ResourceType) -> [K9sJump] {
        k9sConfig?.jumps.filter { $0.sourceGVR.lowercased() == type.gvr.lowercased() || $0.sourceGVR.lowercased() == type.resource.lowercased() } ?? []
    }

    func plugins(for type: ResourceType) -> [K9sPlugin] {
        let aliases = [type.resource, type.kind.lowercased(), type.gvr.lowercased()]
        return k9sConfig?.plugins.filter { plugin in
            plugin.scopes.contains("all") || plugin.scopes.contains(where: { aliases.contains($0.lowercased()) })
        } ?? []
    }

    func performCustomJump(_ jump: K9sJump, from resource: ResourceSummary, type: ResourceType) async {
        guard let target = resourceType(forGVR: jump.targetGVR) else {
            errorMessage = "K9k could not find the custom-jump target \(jump.targetGVR) in this cluster's discovery results."
            return
        }
        let resolvedNamespace = resolvedJumpValue(jump.targetNamespace, resource: resource)
        let resolvedLabelSelector = resolvedJumpValue(jump.labelSelector, resource: resource)
        let resolvedFieldSelector = resolvedJumpValue(jump.fieldSelector, resource: resource)
        let unresolved = resolvedNamespace.unresolved + resolvedLabelSelector.unresolved + resolvedFieldSelector.unresolved
        if !unresolved.isEmpty {
            errorMessage = "Custom jump could not resolve template variable(s): \(unresolved.joined(separator: ", "))."
            return
        }

        let namespace = resolvedNamespace.value.trimmingCharacters(in: .whitespacesAndNewlines)
        workspaceTransitionDepth += 1
        defer { workspaceTransitionDepth = max(0, workspaceTransitionDepth - 1) }
        let wasRestoring = isRestoringNavigation
        isRestoringNavigation = true
        if namespace.lowercased() == "all" {
            selectedNamespace = NamespaceSelection.all
        } else if !namespace.isEmpty {
            if namespaces.contains(namespace) {
                selectedNamespace = namespace
            } else if NamespaceValidator.isValidDNS1123Label(namespace) {
                if !customNamespaces.contains(namespace) {
                    customNamespaces.append(namespace)
                    customNamespaces.sort()
                }
                namespaces.append(namespace)
                namespaces = [NamespaceSelection.all] + Array(Set(namespaces.filter { $0 != NamespaceSelection.all })).sorted()
                selectedNamespace = namespace
            }
        } else if jump.targetNamespace.isEmpty, let sourceNamespace = resource.namespace, !sourceNamespace.isEmpty {
            if namespaces.contains(sourceNamespace) {
                selectedNamespace = sourceNamespace
            } else if NamespaceValidator.isValidDNS1123Label(sourceNamespace) {
                if !customNamespaces.contains(sourceNamespace) {
                    customNamespaces.append(sourceNamespace)
                    customNamespaces.sort()
                }
                namespaces.append(sourceNamespace)
                namespaces = [NamespaceSelection.all] + Array(Set(namespaces.filter { $0 != NamespaceSelection.all })).sorted()
                selectedNamespace = sourceNamespace
            }
        }
        labelSelector = resolvedLabelSelector.value
        fieldSelector = resolvedFieldSelector.value
        selectorResourceTypeID = target.id
        selectedResources.removeAll()
        selectedResourceType = target
        isRestoringNavigation = wasRestoring
        recordNavigation(to: target)
        await loadResources()
    }

    func resourceType(forK9sAlias name: String) -> ResourceType? {
        var visited = Set<String>()
        func resolve(_ target: String) -> ResourceType? {
            let normalized = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let direct = discoveredResources.first(where: { type in
                type.resource.lowercased() == normalized || type.shortNames.map { $0.lowercased() }.contains(normalized) || type.gvr.lowercased() == normalized
            }) {
                return direct
            }
            guard visited.insert(normalized).inserted,
                  let alias = k9sAliases.first(where: { $0.name.lowercased() == normalized }) else { return nil }
            return resolve(alias.target)
        }
        return resolve(name)
    }

    /// Single-pass deterministic `{{...}}` template scanner. Substituted values
    /// are never re-scanned, and missing/unknown variables are returned explicitly.
    func resolvedJumpValue(_ source: String, resource: ResourceSummary) -> (value: String, unresolved: [String]) {
        let raw = resource.raw?.objectValue ?? [:]
        let metadata = raw["metadata"]?.objectValue ?? [:]
        let labels = metadata["labels"]?.objectValue ?? [:]
        let annotations = metadata["annotations"]?.objectValue ?? [:]

        var output = ""
        var unresolved: [String] = []
        var cursor = source.startIndex

        while cursor < source.endIndex {
            guard let openRange = source.range(of: "{{", range: cursor..<source.endIndex) else {
                output.append(contentsOf: source[cursor...])
                break
            }
            output.append(contentsOf: source[cursor..<openRange.lowerBound])
            guard let closeRange = source.range(of: "}}", range: openRange.upperBound..<source.endIndex) else {
                output.append(contentsOf: source[openRange.lowerBound...])
                break
            }
            let token = String(source[openRange.upperBound..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if token == ".metadata.name" {
                output.append(resource.name)
            } else if token == ".metadata.namespace" {
                if let ns = resource.namespace, !ns.isEmpty {
                    output.append(ns)
                } else {
                    unresolved.append(token)
                }
            } else if token.hasPrefix(".metadata.labels.") {
                let key = String(token.dropFirst(".metadata.labels.".count))
                if let resolved = labels[key]?.stringValue {
                    output.append(resolved)
                } else {
                    unresolved.append(token)
                }
            } else if token.hasPrefix(".metadata.annotations.") {
                let key = String(token.dropFirst(".metadata.annotations.".count))
                if let resolved = annotations[key]?.stringValue {
                    output.append(resolved)
                } else {
                    unresolved.append(token)
                }
            } else {
                unresolved.append(token)
            }
            cursor = closeRange.upperBound
        }
        return (output, unresolved)
    }
}
