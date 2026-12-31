import AppKit
import Charts
import SwiftUI
import UniformTypeIdentifiers

/// Builds loopback-only HTTP URLs for benchmarking while safely bracketing
/// IPv6 literals, preserving query strings, and rejecting authority-relative
/// (`//evil.example`) paths.
enum HTTPBenchmarkURLBuilder {
    static func build(binding: PortForwardBinding, path: String) -> URL? {
        guard BenchmarkHistoryStore.isLoopback(binding.localAddress),
              (1...65535).contains(binding.localPort) else {
            return nil
        }
        var raw = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fragmentIndex = raw.firstIndex(of: "#") {
            raw = String(raw[..<fragmentIndex])
        }
        if raw.isEmpty { raw = "/" }
        guard !raw.hasPrefix("//") else { return nil }
        if !raw.hasPrefix("/") { raw = "/\(raw)" }

        let pathPart: String
        let queryPart: String?
        if let qIndex = raw.firstIndex(of: "?") {
            pathPart = String(raw[..<qIndex])
            queryPart = String(raw[raw.index(after: qIndex)...])
        } else {
            pathPart = raw
            queryPart = nil
        }

        let host = binding.formattedLocalHost
        guard !host.isEmpty else { return nil }
        var urlString = "http://\(host):\(binding.localPort)\(pathPart)"
        if let queryPart, !queryPart.isEmpty {
            urlString += "?\(queryPart)"
        }
        return URL(string: urlString)
    }
}

/// Refuses all HTTP redirects so loopback benchmarks can never be bounced to
/// link-local metadata endpoints, LAN hosts, or external servers (SSRF).
final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Native equivalent of K9s' `hey`-backed benchmark. It intentionally targets
/// only a K9k-owned loopback forward, refuses redirects, streams/discards
/// response bodies up to a strict cap, and resolves the live forward by ID.
struct HTTPBenchmarkView: View {
    @Environment(ClusterStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let forwardID: ActivePortForward.ID
    let history: BenchmarkHistoryStore

    @State private var path = "/"
    @State private var requests = 200
    @State private var requestsText = "200"
    @State private var concurrency = 1
    @State private var isRunning = false
    @State private var result: BenchmarkResult?
    @State private var task: Task<Void, Never>?
    @State private var runError: String?
    @State private var exportError: String?
    @State private var confirmClearHistory = false

    private var activeForward: ActivePortForward? {
        store.activePortForwards.first(where: { $0.id == forwardID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("HTTP Benchmark").font(.title2.weight(.semibold))
            if let forward = activeForward {
                Text(forward.binding.endpoint)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
            } else {
                Label("This port forward is no longer active.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            if store.isReadOnly {
                Label("Read-only Mode is active. Loopback HTTP requests are still local GET probes, but avoid benchmarking mutating endpoints.", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let runError {
                Label(runError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            Form {
                TextField("Path", text: $path)
                    .disabled(isRunning)
                HStack {
                    Text("Requests")
                    Spacer()
                    TextField("Count", text: $requestsText)
                        .frame(width: 72)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: requestsText) { _, newValue in
                            if let parsed = Int(newValue.trimmingCharacters(in: .whitespacesAndNewlines)),
                               (1...10_000).contains(parsed) {
                                requests = parsed
                            }
                        }
                    Stepper("", value: $requests, in: 1...10_000)
                        .labelsHidden()
                        .accessibilityLabel("Requests count")
                }
                .disabled(isRunning)
                Stepper("Concurrency: \(concurrency)", value: $concurrency, in: 1...min(100, requests))
                    .disabled(isRunning)
            }
            .formStyle(.grouped)

            if let result {
                resultSummary(result)
            }
            historySummary

            HStack {
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isRunning)
                Spacer()
                if isRunning {
                    ProgressView().controlSize(.small)
                    Button("Cancel", role: .destructive) { task?.cancel() }
                } else {
                    Button("Run Benchmark") { run() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(activeForward?.connectionState.isConnected != true)
                }
            }
        }
        .padding(24)
        .frame(width: 540)
        .interactiveDismissDisabled(isRunning)
        .onChange(of: requests) { _, updated in
            let text = String(updated)
            if requestsText != text { requestsText = text }
            if concurrency > min(100, updated) {
                concurrency = max(1, min(100, updated))
            }
        }
        .onChange(of: activeForward?.connectionState.isConnected) { _, connected in
            if connected != true && isRunning {
                task?.cancel()
                runError = "Benchmark cancelled because the port forward disconnected."
            }
        }
        .onDisappear { task?.cancel() }
        .confirmationDialog("Clear benchmark history?", isPresented: $confirmClearHistory, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { history.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes all \(history.entries.count) session benchmark entries from memory.")
        }
        .alert(
            "K9k could not export benchmark history",
            isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })
        ) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    private func run() {
        runError = nil
        guard let forward = activeForward, forward.connectionState.isConnected else {
            runError = "The selected loopback port forward is not connected."
            return
        }
        let requested = requests
        let parallelism = max(1, min(concurrency, min(100, requested)))
        guard let url = HTTPBenchmarkURLBuilder.build(binding: forward.binding, path: path) else {
            runError = "K9k benchmarks only valid paths on an active loopback port forward."
            return
        }
        let recordedBinding = forward.binding
        let recordedPath = path
        isRunning = true
        result = nil
        task = Task {
            let start = ContinuousClock.now
            let outcome = await runRequests(url: url, count: requested, concurrency: parallelism)
            guard !Task.isCancelled else {
                isRunning = false
                return
            }
            let duration = start.duration(to: .now).components
            let elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            let finished = BenchmarkResult(
                requested: requested,
                completed: outcome.count,
                successful: outcome.filter { $0.success }.count,
                elapsed: max(elapsed, 0.001),
                totalMilliseconds: outcome.reduce(0) { $0 + $1.milliseconds }
            )
            result = finished
            history.record(finished, binding: recordedBinding, path: recordedPath)
            isRunning = false
        }
    }

    private func runRequests(url: URL, count: Int, concurrency: Int) async -> [RequestOutcome] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = concurrency
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
        let delegate = NoRedirectSessionDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await withTaskGroup(of: RequestOutcome?.self, returning: [RequestOutcome].self) { group in
            var next = 0
            var outcomes: [RequestOutcome] = []
            func submit() {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    let start = ContinuousClock.now
                    do {
                        let (bytes, response) = try await session.bytes(from: url)
                        var consumed = 0
                        for try await _ in bytes {
                            consumed += 1
                            if consumed > FeatureLimits.maxBenchmarkResponseBytes {
                                throw URLError(.dataLengthExceedsMaximum)
                            }
                        }
                        let duration = start.duration(to: .now)
                        let ms = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
                        let ok = (response as? HTTPURLResponse).map { (200...399).contains($0.statusCode) } ?? false
                        return RequestOutcome(success: ok, milliseconds: ms)
                    } catch {
                        let duration = start.duration(to: .now)
                        let ms = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
                        return RequestOutcome(success: false, milliseconds: ms)
                    }
                }
            }
            while next < min(count, concurrency) && !Task.isCancelled {
                submit()
                next += 1
            }
            while let outcome = await group.next() {
                if let outcome { outcomes.append(outcome) }
                if next < count && !Task.isCancelled {
                    submit()
                    next += 1
                }
            }
            return outcomes
        }
    }

    private func resultSummary(_ result: BenchmarkResult) -> some View {
        GroupBox("Latest Result") {
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 7) {
                GridRow { Text("Completed"); Text("\(result.completed) / \(result.requested)").monospacedDigit() }
                GridRow { Text("Successful"); Text("\(result.successful)").monospacedDigit() }
                GridRow { Text("Failed"); Text("\(result.failed)").monospacedDigit() }
                GridRow { Text("Rate"); Text(String(format: "%.1f requests/sec", result.requestsPerSecond)).monospacedDigit() }
                GridRow { Text("Mean latency"); Text(String(format: "%.1f ms", result.meanMilliseconds)).monospacedDigit() }
                GridRow { Text("Total time"); Text(String(format: "%.2f sec", result.elapsed)).monospacedDigit() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var historySummary: some View {
        if !history.entries.isEmpty {
            GroupBox("This K9k Session") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("\(history.entries.count) recent local runs")
                        Spacer()
                        Text(String(format: "Avg %.1f req/sec · %.1f ms", history.averageRate, history.averageLatencyMilliseconds))
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                            .monospacedDigit()
                    }
                    Chart(history.entries.reversed()) { entry in
                        LineMark(
                            x: .value("Run", entry.recordedAt),
                            y: .value("Requests per second", entry.requestsPerSecond)
                        )
                        .foregroundStyle(.tint)
                        PointMark(
                            x: .value("Run", entry.recordedAt),
                            y: .value("Requests per second", entry.requestsPerSecond)
                        )
                        .symbol(entry.failed == 0 ? .circle : .triangle)
                        .foregroundStyle(entry.failed == 0
                            ? ResourceStatusStyle.statusColor(for: "healthy", contrast: colorSchemeContrast, colorScheme: .light)
                            : ResourceStatusStyle.warningColor(contrast: colorSchemeContrast, colorScheme: .light))
                        .accessibilityLabel("\(entry.loopbackEndpoint) \(entry.path), \(String(format: "%.1f", entry.requestsPerSecond)) requests per second, \(entry.failed == 0 ? "all succeeded" : "\(entry.failed) failed")")
                    }
                    .chartYAxisLabel("req/sec")
                    .frame(height: 110)
                    HStack {
                        Text("Kept only in memory (query strings stripped); export is explicit.")
                            .font(.caption)
                            .foregroundStyle(ResourceStatusStyle.secondaryTextColor(contrast: colorSchemeContrast))
                        Spacer()
                        Button("Export JSON…") { exportHistory() }
                        Button("Clear", role: .destructive) { confirmClearHistory = true }
                    }
                }
            }
        }
    }

    private func exportHistory() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "k9k-loopback-benchmark-history.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        if store.isDisposableOnly {
            panel.directoryURL = FileManager.default.temporaryDirectory
        }
        Task { @MainActor in
            let response = await panel.begin()
            guard response == .OK, let url = panel.url else { return }
            do {
                try history.exportData().write(to: url, options: .atomic)
            } catch {
                exportError = SensitiveMetadataRedactor.redactText(error.localizedDescription)
            }
        }
    }
}

private struct RequestOutcome {
    let success: Bool
    let milliseconds: Double
}
