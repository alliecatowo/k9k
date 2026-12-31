import SwiftUI

enum PodTerminalMode { case shell, attach }

/// A Kubernetes exec/attach session hosted in an AppKit terminal emulator via
/// the shared session-scoped `ExecTerminalSheetView`.
struct TerminalSessionView: View {
    @Environment(ClusterStore.self) private var store
    let resource: ResourceSummary
    let initialMode: PodTerminalMode

    @State private var selectedContainer = ""
    @State private var access: AccessReview?
    @AppStorage("terminal.preferredShell") private var preferredShell = "/bin/sh"

    private var liveResource: ResourceSummary {
        store.resource(for: resource.id) ?? resource
    }

    private var containers: [String] {
        let spec = liveResource.raw?.objectValue?["spec"]?.objectValue
        let regular = spec?["containers"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        let ephemeral = spec?["ephemeralContainers"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        return regular + ephemeral
    }

    private var missingNamespace: Bool {
        liveResource.namespace?.isEmpty != false
    }

    var body: some View {
        ExecTerminalSheetView(
            title: initialMode == .attach ? "Pod Attach" : "Pod Terminal",
            subtitle: "\(liveResource.namespace ?? "—") / \(liveResource.name) · active Kubernetes context",
            footerNote: initialMode == .attach
                ? "ANSI/VT terminal · attaches directly to the selected container process"
                : "ANSI/VT terminal · copy/paste and keyboard input are sent directly to the selected Pod",
            startButtonTitle: initialMode == .attach ? "Attach to Process" : "Start Shell",
            access: access,
            missingNamespace: missingNamespace,
            containers: containers,
            selectedContainer: $selectedContainer,
            showsShellControls: initialMode == .shell,
            preferredShell: $preferredShell,
            shellAccessibilityLabel: "Shell program to execute in the Pod",
            confirmInterrupt: initialMode == .attach
        ) { sessionID, shellProgram in
            if initialMode == .attach {
                await store.openAttach(sessionID: sessionID, for: liveResource, container: selectedContainer)
            } else if let shellProgram {
                await store.openExec(sessionID: sessionID, for: liveResource, command: [shellProgram], container: selectedContainer)
            }
        }
        .onAppear {
            if selectedContainer.isEmpty { selectedContainer = containers.first ?? "" }
        }
        .onChange(of: containers) { _, updated in
            if selectedContainer.isEmpty || !updated.contains(selectedContainer) {
                selectedContainer = updated.first ?? ""
            }
        }
        .task(id: "\(liveResource.id)|\(initialMode)") {
            if initialMode == .attach {
                access = await store.podAttachAccess(for: liveResource)
            } else {
                access = await store.podExecAccess(for: liveResource)
            }
        }
    }
}
