import AppKit
import SwiftUI

struct LogStreamView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(WorkspaceCommandRouter.self) private var commandRouter: WorkspaceCommandRouter?
    let resource: ResourceSummary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @State private var filterScopeID = UUID()
    @State private var isFollowing = true
    @State private var selectedContainerID = ""
    @State private var previous = false
    @State private var timestamps = true
    @State private var tailLines = 500
    @State private var sinceSeconds: Int?
    @State private var filter = ""
    @State private var wrapsLines = false
    @State private var hasStarted = false
    @State private var isReconnecting = false
    @State private var suppressFollowAutoReload = false
    @State private var pendingLineCount = 0
    @State private var activeMatchLineNumber: Int?
    @State private var scrollToLatestNonce = 0
    @State private var scrollToMatchNonce = 0
    @State private var accessCheckPrefill: AccessCheckPrefill?
    @State private var contextManagerPresented = false
    @FocusState private var filterFieldFocused: Bool

    private var liveResource: ResourceSummary {
        store.resource(for: resource.id) ?? resource
    }

    private var containers: [LogContainerChoice] {
        let spec = liveResource.raw?.objectValue?["spec"]?.objectValue ?? [:]
        return LogContainerChoice.choices(in: spec)
    }

    private var selectedContainer: LogContainerChoice? {
        containers.first { $0.id == selectedContainerID }
    }

    private var trimmedFilter: String {
        filter.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var totalReceivedLineCount: Int {
        store.logLines.count + store.droppedLogLineCount
    }

    private var visibleEntries: [LogLineEntry] {
        let baseOffset = store.droppedLogLineCount
        let query = trimmedFilter
        if query.isEmpty {
            return store.logLines.enumerated().map { offset, line in
                LogLineEntry(lineNumber: baseOffset + offset + 1, text: line)
            }
        }
        var matches: [LogLineEntry] = []
        for (offset, line) in store.logLines.enumerated() where line.localizedCaseInsensitiveContains(query) {
            matches.append(LogLineEntry(lineNumber: baseOffset + offset + 1, text: line))
        }
        return matches
    }

    private var lifecycleState: LogStreamLifecycleState {
        if store.isLoadingLogs {
            return isReconnecting ? .reconnecting : .connecting
        }
        if let diagnostic = store.logDiagnostic {
            if diagnostic.category == .forbidden {
                return .permissionDenied
            }
            if diagnostic.canSwitchToCurrentLogs {
                return .previousContainerUnavailable
            }
            return .error(diagnostic.title)
        }
        if store.activeLogStreamID != nil {
            return isFollowing ? .streaming : .paused
        }
        if store.logLines.isEmpty {
            return .emptyLogs
        }
        return .streamEnded
    }

    var body: some View {
        let entries = visibleEntries
        let matchIndex = activeMatchIndex(in: entries)
        let activeLineNumber = matchIndex.map { entries[$0].lineNumber }

        VStack(spacing: 0) {
            headerBar(entries: entries)
            Divider()
            optionsBar
            Divider()
            filterBar(entries: entries, activeMatchIndex: matchIndex)

            if store.droppedLogLineCount > 0 {
                Text("K9k kept the newest 10,000 streamed lines; \(store.droppedLogLineCount) earlier line\(store.droppedLogLineCount == 1 ? "" : "s") were discarded from this view.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 6)
            }

            if let diagnostic = store.logDiagnostic, !store.logLines.isEmpty {
                InlineRecoveryBanner(
                    diagnostic: diagnostic,
                    secondaryActionTitle: diagnostic.canSwitchToCurrentLogs ? "View Current Container Logs" : nil,
                    onSecondaryAction: diagnostic.canSwitchToCurrentLogs ? { switchToCurrentLogs() } : nil,
                    onCheckAccess: { accessCheckPrefill = $0 },
                    onRetry: { retry(for: diagnostic) }
                )
            } else if !entries.isEmpty {
                streamLifecycleStrip(entries: entries)
            }

            logContent(entries: entries, activeLineNumber: activeLineNumber)
        }
        .frame(minWidth: 760, minHeight: 440)
        .task {
            selectedContainerID = containers.first?.id ?? ""
            hasStarted = true
            await openSelectedLogs()
        }
        .onChange(of: store.isLoadingLogs) { _, loading in
            if !loading {
                isReconnecting = false
            }
        }
        .onChange(of: containers.map(\.id)) { _, ids in
            if selectedContainerID.isEmpty, let first = ids.first {
                selectedContainerID = first
            }
        }
        .onChange(of: selectedContainerID) { previousID, newID in
            if selectedContainer?.supportsPrevious == false { previous = false }
            // The initial selection is established by the task above; do not
            // immediately cancel and reopen that first stream unless it failed
            // or finished (for example when container metadata hydrated late).
            guard hasStarted, !newID.isEmpty else { return }
            if !previousID.isEmpty || store.logDiagnostic != nil || store.activeLogStreamID == nil {
                reload(reconnecting: true)
            }
        }
        .onChange(of: isFollowing) { _, following in
            guard following else { return }
            pendingLineCount = 0
            if suppressFollowAutoReload {
                suppressFollowAutoReload = false
                return
            }
            if hasStarted && store.activeLogStreamID == nil {
                reload(reconnecting: true)
            } else if store.activeLogStreamID != nil {
                scrollToLatestNonce &+= 1
            }
        }
        .onChange(of: previous) { _, _ in guard hasStarted else { return }; reload(reconnecting: true) }
        .onChange(of: timestamps) { _, _ in guard hasStarted else { return }; reload(reconnecting: true) }
        .onChange(of: tailLines) { _, _ in guard hasStarted else { return }; reload(reconnecting: true) }
        .onChange(of: sinceSeconds) { _, _ in guard hasStarted else { return }; reload(reconnecting: true) }
        .onChange(of: filter) { _, _ in
            let currentEntries = visibleEntries
            if trimmedFilter.isEmpty {
                activeMatchLineNumber = nil
            } else {
                activeMatchLineNumber = currentEntries.first?.lineNumber
                if !currentEntries.isEmpty {
                    scrollToMatchNonce &+= 1
                }
            }
        }
        .onAppear { commandRouter?.registerLogFilterScope(filterScopeID) }
        .onChange(of: commandRouter?.logFilterFocusCount ?? 0) { oldValue, newValue in
            guard newValue != oldValue else { return }
            filterFieldFocused = true
        }
        .sheet(item: $accessCheckPrefill) { prefill in
            AccessCheckView(initialType: store.selectedResourceType, initialResource: liveResource, prefill: prefill)
        }
        .sheet(isPresented: $contextManagerPresented) {
            KubeconfigContextManagerView(isPresented: $contextManagerPresented)
        }
        .onDisappear {
            commandRouter?.unregisterLogFilterScope(filterScopeID)
            Task { await store.closeLogs() }
        }
    }

    private func headerBar(entries: [LogLineEntry]) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(liveResource.name)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(liveResource.name)
                    lifecycleStatusBadge
                }
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if store.activeLogStreamID == nil && !store.isLoadingLogs {
                    if let diagnostic = store.logDiagnostic {
                        Button {
                            retry(for: diagnostic)
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("logs.retryButton")
                    } else {
                        Button {
                            reattach()
                        } label: {
                            Label("Reattach", systemImage: "arrow.clockwise.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityLabel("Reattach log stream")
                        .accessibilityHint("Reopens a live following log stream for this container")
                        .accessibilityIdentifier("logs.reattachButton")
                    }
                } else if store.activeLogStreamID != nil {
                    if isFollowing {
                        Button {
                            isFollowing = false
                        } label: {
                            Label("Pause", systemImage: "pause.fill")
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Pause following logs")
                        .accessibilityIdentifier("logs.pauseButton")
                    } else {
                        Button {
                            resumeFollow()
                        } label: {
                            Label("Follow", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityLabel("Resume following logs")
                        .accessibilityIdentifier("logs.followButton")
                    }
                }

                Button("Reload") { reload(reconnecting: true) }
                    .keyboardShortcut("r", modifiers: .command)
                    .controlSize(.small)
                    .disabled(store.isLoadingLogs)
                Button("Copy") { copyVisibleLines(entries) }
                    .controlSize(.small)
                    .disabled(entries.isEmpty)
                Button("Save…") { saveVisibleLines(entries) }
                    .controlSize(.small)
                    .disabled(entries.isEmpty)
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var lifecycleStatusBadge: some View {
        HStack(spacing: 5) {
            if lifecycleState.showsProgress {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: lifecycleState.symbolName)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(lifecycleState.tintColor)
                    .accessibilityHidden(true)
            }
            Text(lifecycleState.title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(lifecycleState.tintColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(lifecycleState.tintColor.opacity(0.12), in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Log stream status: \(lifecycleState.title)")
        .accessibilityIdentifier("logs.lifecycleStatus")
    }

    private var headerSubtitle: String {
        var parts: [String] = []
        if let ns = liveResource.namespace, !ns.isEmpty {
            parts.append(ns)
        }
        if let container = selectedContainer {
            parts.append(container.title)
        }
        parts.append(previous ? "previous container logs" : "current container logs")
        return parts.joined(separator: " · ")
    }

    private var optionsBar: some View {
        WrappingHStackLayout(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            if containers.count > 1 {
                Picker("Container", selection: $selectedContainerID) {
                    ForEach(containers) { container in
                        Text(container.title).tag(container.id)
                    }
                }
                .frame(maxWidth: 200)
                .accessibilityLabel("Pod container")
                .accessibilityHint("Switches between app, init, and ephemeral container logs")
            }
            Menu {
                Picker("Recent lines", selection: $tailLines) {
                    Text("100 lines").tag(100)
                    Text("500 lines").tag(500)
                    Text("2,000 lines").tag(2_000)
                    Text("5,000 lines").tag(5_000)
                    Text("10,000 lines").tag(10_000)
                }
            } label: {
                Label("\(tailLines) lines", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Menu {
                Picker("Start time", selection: $sinceSeconds) {
                    Text("Any available time").tag(Optional<Int>.none)
                    Text("Last 5 minutes").tag(Optional(5 * 60))
                    Text("Last 15 minutes").tag(Optional(15 * 60))
                    Text("Last hour").tag(Optional(60 * 60))
                    Text("Last 6 hours").tag(Optional(6 * 60 * 60))
                    Text("Last day").tag(Optional(24 * 60 * 60))
                }
            } label: {
                Label(sinceLabel, systemImage: "clock.arrow.circlepath")
            }
            Toggle("Previous", isOn: $previous)
                .toggleStyle(.switch)
                .disabled(selectedContainer?.supportsPrevious == false)
                .help(selectedContainer?.supportsPrevious == false ? "Kubernetes previous logs are only available for regular containers." : "Show logs from the previous container instance")
            Toggle("Timestamps", isOn: $timestamps).toggleStyle(.switch)
            Toggle("Follow", isOn: $isFollowing).toggleStyle(.switch)
            Toggle("Wrap", isOn: $wrapsLines).toggleStyle(.switch)
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func filterBar(entries: [LogLineEntry], activeMatchIndex: Int?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Filter log lines", text: $filter)
                .textFieldStyle(.roundedBorder)
                .focused($filterFieldFocused)
                .accessibilityLabel("Filter log lines")
                .accessibilityIdentifier("logs.filterField")
                .onSubmit {
                    stepMatch(by: 1)
                }
                .onKeyPress(.escape) {
                    if !filter.isEmpty {
                        filter = ""
                    } else {
                        filterFieldFocused = false
                    }
                    return .handled
                }

            if !trimmedFilter.isEmpty {
                matchFeedbackLabel(entries: entries, activeMatchIndex: activeMatchIndex)
                HStack(spacing: 2) {
                    Button {
                        stepMatch(by: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .controlSize(.small)
                    .disabled(entries.isEmpty)
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .help("Previous matching log line (⇧⌘G)")
                    .accessibilityLabel("Previous matching log line")
                    .accessibilityIdentifier("logs.previousMatchButton")

                    Button {
                        stepMatch(by: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .controlSize(.small)
                    .disabled(entries.isEmpty)
                    .keyboardShortcut("g", modifiers: .command)
                    .help("Next matching log line (⌘G)")
                    .accessibilityLabel("Next matching log line")
                    .accessibilityIdentifier("logs.nextMatchButton")
                }
                Button("Clear Filter") { filter = "" }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .accessibilityIdentifier("logs.clearFilterButton")
            } else {
                Text("\(store.logLines.count) line\(store.logLines.count == 1 ? "" : "s")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .accessibilityIdentifier("logs.lineCount")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func matchFeedbackLabel(entries: [LogLineEntry], activeMatchIndex: Int?) -> some View {
        let total = store.logLines.count
        let label: String
        if entries.isEmpty {
            label = "0 of \(total) lines"
        } else if let idx = activeMatchIndex {
            label = "Match \(idx + 1) of \(entries.count) (\(total) total)"
        } else {
            label = "\(entries.count) of \(total) lines"
        }
        return Text(label)
            .font(.caption.monospacedDigit())
            .foregroundStyle(entries.isEmpty && total > 0 ? .orange : .secondary)
            .fixedSize()
            .accessibilityIdentifier("logs.matchCount")
    }

    @ViewBuilder
    private func streamLifecycleStrip(entries: [LogLineEntry]) -> some View {
        if lifecycleState == .streamEnded {
            HStack(spacing: 10) {
                Image(systemName: "stop.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Stream ended — showing \(store.logLines.count) line\(store.logLines.count == 1 ? "" : "s"). Reattach to follow new output.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    if !entries.isEmpty {
                        Button("Jump to Latest") {
                            scrollToLatestNonce &+= 1
                        }
                        .controlSize(.small)
                    }
                    Button("Reattach") {
                        reattach()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
                .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04))
            .overlay(alignment: .top) { Divider() }
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityIdentifier("logs.streamEndedStrip")
        } else if lifecycleState == .paused {
            HStack(spacing: 10) {
                Image(systemName: "pause.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(pendingLineCount > 0
                    ? "Following paused — \(pendingLineCount) new line\(pendingLineCount == 1 ? "" : "s") arrived while paused."
                    : "Following paused — live log output continues buffering while you inspect earlier lines.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(pendingLineCount > 0 ? "Jump to Latest (\(pendingLineCount))" : "Jump to Latest") {
                    resumeFollow()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.08))
            .overlay(alignment: .top) { Divider() }
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityIdentifier("logs.pausedStrip")
        } else if lifecycleState == .reconnecting {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Reconnecting pod log stream…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.08))
            .overlay(alignment: .top) { Divider() }
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    @ViewBuilder
    private func logContent(entries: [LogLineEntry], activeLineNumber: Int?) -> some View {
        if store.isLoadingLogs && store.logLines.isEmpty {
            VStack(spacing: 8) {
                ProgressView(isReconnecting ? "Reconnecting pod logs…" : "Opening pod logs…")
                    .controlSize(.small)
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let diagnostic = store.logDiagnostic, store.logLines.isEmpty {
            PermissionRecoveryEmptyView(
                diagnostic: diagnostic,
                onSwitchToCurrentLogs: diagnostic.canSwitchToCurrentLogs ? { switchToCurrentLogs() } : nil,
                onSwitchContext: switchContextAction,
                onChooseKubeconfig: {
                    if let path = KubeconfigFilePicker.chooseFile() {
                        Task { await store.reloadKubeconfig(path: path) }
                    }
                },
                onCheckAccess: { accessCheckPrefill = $0 },
                onRetry: { retry(for: diagnostic) }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if entries.isEmpty && !trimmedFilter.isEmpty {
            ContentUnavailableView {
                Label("No matching log lines", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("None of the \(store.logLines.count) streamed line\(store.logLines.count == 1 ? "" : "s") match “\(trimmedFilter)”.")
            } actions: {
                Button("Clear Filter") { filter = "" }
                    .buttonStyle(.borderedProminent)
                if store.activeLogStreamID == nil && !store.isLoadingLogs {
                    Button("Reattach") { reattach() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if entries.isEmpty && store.activeLogStreamID == nil {
            ContentUnavailableView {
                Label("No Log Output", systemImage: "doc.text")
            } description: {
                Text(emptyLogsDescription)
            } actions: {
                Button("Reattach") { reattach() }
                    .buttonStyle(.borderedProminent)
                Button("Retry") { reload(reconnecting: true) }
                if previous {
                    Button("View Current Container Logs") { switchToCurrentLogs() }
                }
                if sinceSeconds != nil {
                    Button("Show Any Time") { sinceSeconds = nil }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if entries.isEmpty && store.activeLogStreamID != nil {
            VStack(spacing: 8) {
                ProgressView("Waiting for log output…")
                    .controlSize(.small)
                Text("Connected to \(liveResource.name); new log lines will appear here as the container writes them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(entries) { entry in
                                logLineRow(entry, isActiveMatch: entry.lineNumber == activeLineNumber)
                                    .id(entry.id)
                            }
                        }
                        .padding()
                    }
                    if pendingLineCount > 0 {
                        Button {
                            resumeFollow()
                            scrollToLatest(entries: entries, with: proxy)
                        } label: {
                            Label("Jump to latest (\(pendingLineCount))", systemImage: "arrow.down.to.line.compact")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .padding(16)
                        .accessibilityLabel("Jump to latest log output")
                        .accessibilityHint("Resumes following \(pendingLineCount) new log line\(pendingLineCount == 1 ? "" : "s")")
                    }
                }
                .onChange(of: totalReceivedLineCount) { previousCount, count in
                    guard count > previousCount else { return }
                    if isFollowing {
                        pendingLineCount = 0
                        scrollToLatest(entries: entries, with: proxy)
                    } else {
                        pendingLineCount += count - previousCount
                    }
                }
                .onChange(of: scrollToLatestNonce) { _, _ in
                    scrollToLatest(entries: entries, with: proxy)
                }
                .onChange(of: scrollToMatchNonce) { _, _ in
                    scrollToActiveMatch(entries: entries, with: proxy)
                }
            }
        }
    }

    private func logLineRow(_ entry: LogLineEntry, isActiveMatch: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(entry.lineNumber)")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(isActiveMatch ? Color.accentColor : .secondary)
                .monospacedDigit()
                .frame(minWidth: 36, alignment: .trailing)
                .accessibilityHidden(true)

            highlightedText(entry.text, query: trimmedFilter)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(wrapsLines ? nil : 1)
                .fixedSize(horizontal: !wrapsLines, vertical: true)
                .frame(maxWidth: wrapsLines ? .infinity : nil, alignment: .leading)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(
            isActiveMatch ? Color.accentColor.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
        )
    }

    private func highlightedText(_ line: String, query: String) -> Text {
        guard !query.isEmpty else { return Text(line) }
        var attributed = AttributedString(line)
        var highlight = AttributeContainer()
        highlight[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = Color.accentColor.opacity(0.24)
        var searchStart = line.startIndex
        var highlightedCount = 0
        while searchStart < line.endIndex,
              highlightedCount < 24,
              let matchRange = line.range(of: query, options: .caseInsensitive, range: searchStart..<line.endIndex, locale: .current) {
            guard matchRange.upperBound > searchStart else { break }
            if let attrRange = Range(matchRange, in: attributed) {
                attributed[attrRange].mergeAttributes(highlight)
            }
            searchStart = matchRange.upperBound
            highlightedCount += 1
        }
        return Text(attributed)
    }

    private var emptyLogsDescription: String {
        if previous {
            return "The previous container instance did not emit log lines for the selected window."
        }
        if sinceSeconds != nil {
            return "No log lines were emitted during \(sinceLabel.lowercased()). Try expanding the start time or reattaching."
        }
        return "This container has not emitted log lines for the selected window."
    }

    private var sinceLabel: String {
        switch sinceSeconds {
        case .none: "Any time"
        case .some(300): "Last 5m"
        case .some(900): "Last 15m"
        case .some(3_600): "Last hour"
        case .some(21_600): "Last 6h"
        case .some(86_400): "Last day"
        default: "Recent"
        }
    }

    private func activeMatchIndex(in entries: [LogLineEntry]) -> Int? {
        guard !trimmedFilter.isEmpty, !entries.isEmpty else { return nil }
        if let lineNumber = activeMatchLineNumber,
           let idx = entries.firstIndex(where: { $0.lineNumber == lineNumber }) {
            return idx
        }
        return 0
    }

    private func stepMatch(by delta: Int) {
        let entries = visibleEntries
        guard !trimmedFilter.isEmpty, !entries.isEmpty else { return }
        let current = activeMatchIndex(in: entries) ?? 0
        let next = (current + delta + entries.count) % entries.count
        activeMatchLineNumber = entries[next].lineNumber
        isFollowing = false
        scrollToMatchNonce &+= 1
    }

    private var switchContextAction: (() -> Void)? {
        guard store.contexts.count > 1 else { return nil }
        return {
            if let commandRouter {
                dismiss()
                commandRouter.send(.openContextManager)
            } else {
                contextManagerPresented = true
            }
        }
    }

    private func switchToCurrentLogs() {
        if previous {
            previous = false
        } else {
            reload(reconnecting: true)
        }
    }

    private func resumeFollow() {
        pendingLineCount = 0
        if !isFollowing {
            isFollowing = true
        } else if store.activeLogStreamID == nil {
            reattach()
        } else {
            scrollToLatestNonce &+= 1
        }
    }

    private func reattach() {
        pendingLineCount = 0
        if !isFollowing {
            suppressFollowAutoReload = true
            isFollowing = true
        }
        reload(reconnecting: true)
    }

    private func retry(for diagnostic: OperationalDiagnostic) {
        if diagnostic.category == .unauthorized {
            pendingLineCount = 0
            isReconnecting = true
            Task {
                await store.reloadKubeconfig()
                if store.connectionState == .ready {
                    reload(reconnecting: true)
                } else {
                    isReconnecting = false
                }
            }
        } else {
            reload(reconnecting: true)
        }
    }

    private func reload(reconnecting: Bool = false) {
        pendingLineCount = 0
        isReconnecting = reconnecting
        Task {
            await openSelectedLogs()
        }
    }

    private func scrollToLatest(entries: [LogLineEntry], with proxy: ScrollViewProxy) {
        guard let last = entries.last else { return }
        if accessibilityReduceMotion {
            proxy.scrollTo(last.id, anchor: .bottom)
        } else {
            withAnimation(.linear(duration: 0.1)) {
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
    }

    private func scrollToActiveMatch(entries: [LogLineEntry], with proxy: ScrollViewProxy) {
        guard let idx = activeMatchIndex(in: entries), entries.indices.contains(idx) else { return }
        if accessibilityReduceMotion {
            proxy.scrollTo(entries[idx].id, anchor: .center)
        } else {
            withAnimation(.linear(duration: 0.12)) {
                proxy.scrollTo(entries[idx].id, anchor: .center)
            }
        }
    }

    private func openSelectedLogs() async {
        await store.openLogs(
            for: liveResource,
            container: selectedContainer?.name ?? "",
            previous: previous,
            timestamps: timestamps,
            follow: isFollowing,
            tailLines: tailLines,
            sinceSeconds: sinceSeconds
        )
    }

    private func copyVisibleLines(_ entries: [LogLineEntry]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entries.map(\.text).joined(separator: "\n"), forType: .string)
    }

    private func saveVisibleLines(_ entries: [LogLineEntry]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(liveResource.name)-logs.txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let data = entries.map(\.text).joined(separator: "\n").data(using: .utf8) else {
                store.errorMessage = "K9k could not encode the visible log lines."
                return
            }
            try data.write(to: url, options: .atomic)
        } catch {
            store.errorMessage = "K9k could not save logs: \(error.localizedDescription)"
        }
    }
}

private enum LogStreamLifecycleState: Equatable {
    case connecting
    case reconnecting
    case streaming
    case paused
    case streamEnded
    case permissionDenied
    case previousContainerUnavailable
    case emptyLogs
    case error(String)

    var title: String {
        switch self {
        case .connecting: "Connecting…"
        case .reconnecting: "Reconnecting…"
        case .streaming: "Streaming"
        case .paused: "Paused"
        case .streamEnded: "Stream Ended"
        case .permissionDenied: "Permission Denied"
        case .previousContainerUnavailable: "Previous Container Unavailable"
        case .emptyLogs: "Empty Logs"
        case let .error(title): title
        }
    }

    var symbolName: String {
        switch self {
        case .connecting, .reconnecting: "arrow.triangle.2.circlepath"
        case .streaming: "circle.fill"
        case .paused: "pause.circle.fill"
        case .streamEnded: "stop.circle"
        case .permissionDenied: "hand.raised.fill"
        case .previousContainerUnavailable: "clock.badge.exclamationmark"
        case .emptyLogs: "doc.text"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .connecting: .accentColor
        case .reconnecting, .paused, .permissionDenied, .previousContainerUnavailable, .error: .orange
        case .streaming: .green
        case .streamEnded, .emptyLogs: .secondary
        }
    }

    var showsProgress: Bool {
        self == .connecting || self == .reconnecting
    }
}

private struct LogLineEntry: Identifiable, Hashable {
    let lineNumber: Int
    let text: String
    var id: Int { lineNumber }
}

private struct LogContainerChoice: Identifiable {
    enum Kind: String {
        case app
        case initContainer
        case ephemeral

        var label: String {
            switch self {
            case .app: "App"
            case .initContainer: "Init"
            case .ephemeral: "Ephemeral"
            }
        }
    }

    let name: String
    let kind: Kind

    var id: String { "\(kind.rawValue):\(name)" }
    var title: String { kind == .app ? name : "\(kind.label) · \(name)" }
    var supportsPrevious: Bool { kind == .app }

    static func choices(in spec: [String: JSONValue]) -> [LogContainerChoice] {
        func choices(_ key: String, kind: Kind) -> [LogContainerChoice] {
            (spec[key]?.arrayValue ?? []).compactMap { value in
                guard let name = value.objectValue?["name"]?.stringValue, !name.isEmpty else { return nil }
                return LogContainerChoice(name: name, kind: kind)
            }
        }
        return choices("containers", kind: .app) +
            choices("initContainers", kind: .initContainer) +
            choices("ephemeralContainers", kind: .ephemeral)
    }
}
