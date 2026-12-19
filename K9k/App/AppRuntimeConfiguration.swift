import CoreFoundation
import Foundation

/// Explicit runtime boundary for K9k sessions, local previews, and offline
/// integration/UI harnesses.
///
/// When `isDisposableOnly` is enabled (`--disposable-only` or
/// `K9K_DISPOSABLE_ONLY=1`), K9k:
/// - Stores preferences strictly in an ephemeral per-launch `UserDefaults`
///   suite instead of touching personal `UserDefaults.standard` settings.
/// - Refuses to read or fall back to `$HOME/.kube/config` (including symlinks
///   resolving inside `$HOME/.kube`).
/// - Propagates `K9K_DISPOSABLE_ONLY=1` into every launched `k9k-core` helper
///   so both Swift and Go enforce the exact same boundary independently.
struct AppRuntimeConfiguration: Equatable, Sendable {
    static let disposableDefaultsSuitePrefix = "com.k9k.app.disposable."

    let isDisposableOnly: Bool
    let initialKubeconfigPath: String?
    let initialReadOnlyOverride: Bool?
    let ephemeralDefaultsSuiteName: String?

    init(
        isDisposableOnly: Bool = false,
        initialKubeconfigPath: String? = nil,
        initialReadOnlyOverride: Bool? = nil,
        ephemeralDefaultsSuiteName: String? = nil
    ) {
        self.isDisposableOnly = isDisposableOnly
        let trimmedPath = initialKubeconfigPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialKubeconfigPath = (trimmedPath?.isEmpty == false) ? trimmedPath : nil
        self.initialReadOnlyOverride = initialReadOnlyOverride
        if let suite = ephemeralDefaultsSuiteName, !suite.isEmpty {
            self.ephemeralDefaultsSuiteName = suite
        } else if isDisposableOnly {
            self.ephemeralDefaultsSuiteName = "\(Self.disposableDefaultsSuitePrefix)\(UUID().uuidString)"
        } else {
            self.ephemeralDefaultsSuiteName = nil
        }
    }

    static func disposable(
        kubeconfigPath: String? = nil,
        initialReadOnly: Bool? = nil
    ) -> AppRuntimeConfiguration {
        AppRuntimeConfiguration(
            isDisposableOnly: true,
            initialKubeconfigPath: kubeconfigPath,
            initialReadOnlyOverride: initialReadOnly,
            ephemeralDefaultsSuiteName: "\(Self.disposableDefaultsSuitePrefix)\(UUID().uuidString)"
        )
    }

    static func isValidDisposableSuiteName(_ suite: String) -> Bool {
        guard suite.hasPrefix(disposableDefaultsSuitePrefix) else { return false }
        let suffix = String(suite.dropFirst(disposableDefaultsSuitePrefix.count))
        guard suffix.count == 36, let uuid = UUID(uuidString: suffix) else { return false }
        return uuid.uuidString.caseInsensitiveCompare(suffix) == .orderedSame
    }

    var validatedDisposableSuiteName: String? {
        guard isDisposableOnly,
              let suite = ephemeralDefaultsSuiteName,
              Self.isValidDisposableSuiteName(suite) else {
            return nil
        }
        return suite
    }

    static func fromProcess(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> AppRuntimeConfiguration {
        let optionArguments = Array(arguments.prefix(while: { $0 != "--" }))
        let disposable = optionArguments.contains("--disposable-only") || Self.parseBool(environment["K9K_DISPOSABLE_ONLY"]) == true

        var explicitPath: String? = Self.argumentValue(after: "--kubeconfig", in: optionArguments)
        if explicitPath == nil, let envPath = environment["K9K_DISPOSABLE_KUBECONFIG"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envPath.isEmpty {
            explicitPath = envPath
        }

        let readOnlyOverride: Bool?
        if optionArguments.contains("--read-only") {
            readOnlyOverride = true
        } else if optionArguments.contains("--writable") {
            readOnlyOverride = false
        } else {
            readOnlyOverride = Self.parseBool(environment["K9K_INITIAL_READ_ONLY"])
        }

        return AppRuntimeConfiguration(
            isDisposableOnly: disposable,
            initialKubeconfigPath: explicitPath,
            initialReadOnlyOverride: readOnlyOverride
        )
    }

    @MainActor private static var activePreferencesOverride: UserDefaults?
    @MainActor private static var activePreferencesSealed = false

    @MainActor
    static func setActivePreferences(_ defaults: UserDefaults?) {
        activePreferencesOverride = defaults
        activePreferencesSealed = false
    }

    @MainActor
    static func sealActivePreferencesIfMatching(_ defaults: UserDefaults) {
        if activePreferencesOverride === defaults {
            activePreferencesSealed = true
        }
    }

    @MainActor
    static var canWriteActivePreferences: Bool {
        !activePreferencesSealed
    }

    @MainActor
    static var activePreferences: UserDefaults {
        activePreferencesOverride ?? .standard
    }

    func makeUserDefaults() -> UserDefaults {
        guard isDisposableOnly else {
            return .standard
        }
        guard let suite = validatedDisposableSuiteName, let isolated = UserDefaults(suiteName: suite) else {
            preconditionFailure("Disposable configuration requires a valid com.k9k.app.disposable.<UUID> suite name.")
        }
        return isolated
    }

    @discardableResult
    func cleanupEphemeralDefaults(isolatedDefaults: UserDefaults? = nil) -> Bool {
        guard let suite = validatedDisposableSuiteName else { return false }
        let target = isolatedDefaults ?? UserDefaults(suiteName: suite)
        target?.removePersistentDomain(forName: suite)
        _ = CFPreferencesAppSynchronize(suite as CFString)
        return true
    }

    /// Returns `true` when `rawPath` is safe to open under this configuration.
    /// Disposable-only mode rejects colon-delimited path lists and any path
    /// that lexically or via symlink resolution falls inside either the
    /// environment's `$HOME/.kube` or the real user account's `NSHomeDirectory()/.kube`.
    func isPathPermitted(_ rawPath: String, homeDirectory: String? = nil) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(":"),
              !trimmed.contains("\0"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r") else {
            return false
        }
        guard isDisposableOnly else { return true }
        return !Self.isPathInsideUserKubeDirectory(trimmed, homeDirectory: homeDirectory)
    }

    static func isPathInsideUserKubeDirectory(_ rawPath: String, homeDirectory: String? = nil) -> Bool {
        let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return false }

        let explicitHome = homeDirectory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let envHome = ProcessInfo.processInfo.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let realHome = NSHomeDirectory().trimmingCharacters(in: .whitespacesAndNewlines)

        var resolvedHomes: [String] = []
        if let explicitHome, !explicitHome.isEmpty {
            resolvedHomes.append(explicitHome)
        }
        if let envHome, !envHome.isEmpty {
            resolvedHomes.append(envHome)
        }

        let realKubeDirectories = realAccountKubeDirectories(for: realHome)

        let expandedCandidate = expandTilde(
            in: trimmedPath,
            explicitHome: explicitHome,
            envHome: envHome,
            realHome: realHome
        )
        let lexicalCandidate = URL(fileURLWithPath: expandedCandidate).standardizedFileURL.path

        // Reject lexical paths targeting any candidate home's ~/.kube or the
        // account's real ~/.kube BEFORE touching the filesystem so real ~/.kube
        // is never stat'ed or probed on disk.
        let uniqueHomes = Set(resolvedHomes)
        var lexicalUserKubes: [String] = []
        lexicalUserKubes.reserveCapacity(uniqueHomes.count)
        for home in uniqueHomes {
            let lexicalUserKube = URL(fileURLWithPath: home).appendingPathComponent(".kube").standardizedFileURL.path
            if isWithin(lexicalCandidate, directory: lexicalUserKube) {
                return true
            }
            lexicalUserKubes.append(lexicalUserKube)
        }
        for lexicalRealKube in realKubeDirectories {
            if isWithin(lexicalCandidate, directory: lexicalRealKube) {
                return true
            }
        }

        let canonicalCandidate = canonicalPath(for: expandedCandidate, untouchedPrefixes: realKubeDirectories)

        for lexicalUserKube in lexicalUserKubes {
            let canonicalUserKube = canonicalPath(for: lexicalUserKube, untouchedPrefixes: realKubeDirectories)
            if isWithin(lexicalCandidate, directory: canonicalUserKube)
                || isWithin(canonicalCandidate, directory: lexicalUserKube)
                || isWithin(canonicalCandidate, directory: canonicalUserKube) {
                return true
            }
        }
        for lexicalRealKube in realKubeDirectories {
            if isWithin(canonicalCandidate, directory: lexicalRealKube) {
                return true
            }
        }
        return false
    }

    /// The real account home from the user database (`getpwuid`), which
    /// deliberately ignores `$HOME`: isolated fixtures override `HOME`, but an
    /// inherited `XDG_CONFIG_HOME` may still point at the account's ~/.config.
    static func accountHomeDirectory() -> String? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        let path = String(cString: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    /// Disposable-only gate for an inherited `XDG_CONFIG_HOME` before it is
    /// passed to `k9k-core`. Returns `false` for relative paths, an unknown
    /// account home, or a K9s directory that lexically or via symlinks lies
    /// inside the real account home. Isolated temporary roots (including the
    /// `HOME=$iso XDG_CONFIG_HOME=$iso/.config` fixture layout) are permitted.
    static func isDisposableConfigHomePermitted(_ rawPath: String, accountHome: String? = accountHomeDirectory()) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), let accountHome, !accountHome.isEmpty else { return false }
        let lexicalCandidate = URL(fileURLWithPath: trimmed).appendingPathComponent("k9s").standardizedFileURL.path
        let canonicalCandidate = canonicalPath(for: lexicalCandidate)
        let lexicalHome = URL(fileURLWithPath: accountHome).standardizedFileURL.path
        let canonicalHome = canonicalPath(for: lexicalHome)
        for candidate in [lexicalCandidate, canonicalCandidate] {
            for home in [lexicalHome, canonicalHome] where isWithin(candidate.lowercased(), directory: home.lowercased()) {
                return false
            }
        }
        return true
    }

    private static func realAccountKubeDirectories(for realHome: String) -> [String] {
        guard !realHome.isEmpty else { return [] }
        let lexicalRealKube = URL(fileURLWithPath: realHome).appendingPathComponent(".kube").standardizedFileURL.path
        var directories = [lexicalRealKube]
        if lexicalRealKube.hasPrefix("/var/") || lexicalRealKube.hasPrefix("/tmp/") {
            directories.append("/private" + lexicalRealKube)
        } else if lexicalRealKube.hasPrefix("/private/var/") || lexicalRealKube.hasPrefix("/private/tmp/") {
            directories.append(String(lexicalRealKube.dropFirst("/private".count)))
        }
        return directories
    }

    private static func expandTilde(
        in rawPath: String,
        explicitHome: String?,
        envHome: String?,
        realHome: String
    ) -> String {
        if rawPath == "~" || rawPath.hasPrefix("~/") {
            let effectiveHome: String
            if let explicitHome, !explicitHome.isEmpty {
                effectiveHome = explicitHome
            } else if let envHome, !envHome.isEmpty {
                effectiveHome = envHome
            } else {
                effectiveHome = realHome
            }
            if !effectiveHome.isEmpty {
                let normalizedHome = URL(fileURLWithPath: effectiveHome).standardizedFileURL.path
                if rawPath == "~" {
                    return normalizedHome
                }
                let suffix = String(rawPath.dropFirst(2))
                return normalizedHome == "/" ? "/\(suffix)" : "\(normalizedHome)/\(suffix)"
            }
        }
        return (rawPath as NSString).expandingTildeInPath
    }

    private static func isWithin(_ candidate: String, directory: String) -> Bool {
        candidate == directory || candidate.hasPrefix(directory.hasSuffix("/") ? directory : "\(directory)/")
    }

    private static func canonicalPath(for rawPath: String, untouchedPrefixes: [String] = []) -> String {
        let initial: String
        if rawPath.hasPrefix("/") {
            initial = rawPath
        } else {
            let cwd = FileManager.default.currentDirectoryPath
            initial = cwd.hasSuffix("/") ? "\(cwd)\(rawPath)" : "\(cwd)/\(rawPath)"
        }

        let fm = FileManager.default
        var remaining = initial.split(separator: "/", omittingEmptySubsequences: true).map { String($0) }
        var resolved: [String] = []
        var symlinkHops = 0
        let maxSymlinkHops = 40

        var index = 0
        while index < remaining.count {
            let segment = remaining[index]
            index += 1

            if segment.isEmpty || segment == "." {
                continue
            }
            if segment == ".." {
                if !resolved.isEmpty {
                    resolved.removeLast()
                }
                continue
            }

            let candidate = "/" + (resolved + [segment]).joined(separator: "/")
            let skipProbe = untouchedPrefixes.contains { isWithin(candidate, directory: $0) }
            if !skipProbe,
               symlinkHops < maxSymlinkHops,
               let target = try? fm.destinationOfSymbolicLink(atPath: candidate) {
                symlinkHops += 1
                let targetComponents = target.split(separator: "/", omittingEmptySubsequences: true).map { String($0) }
                if target.hasPrefix("/") {
                    resolved.removeAll(keepingCapacity: true)
                }
                let tail = index < remaining.count ? Array(remaining[index...]) : []
                remaining = targetComponents + tail
                index = 0
                continue
            }

            resolved.append(segment)
        }

        return "/" + resolved.joined(separator: "/")
    }

    private static func argumentValue(after flag: String, in arguments: [String]) -> String? {
        let prefix = "\(flag)="
        var resolved: String?
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let arg = arguments[index]
            if arg == flag {
                let nextIndex = arguments.index(after: index)
                if nextIndex < arguments.endIndex {
                    let next = arguments[nextIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !next.isEmpty, !next.hasPrefix("-") {
                        resolved = next
                        index = arguments.index(after: nextIndex)
                        continue
                    }
                }
            } else if arg.hasPrefix(prefix) {
                let value = String(arg.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty, !value.hasPrefix("-") {
                    resolved = value
                }
            }
            index = arguments.index(after: index)
        }
        return resolved
    }

    private static func parseBool(_ raw: String?) -> Bool? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !normalized.isEmpty else {
            return nil
        }
        switch normalized {
        case "1", "true", "yes": return true
        case "0", "false", "no": return false
        default: return nil
        }
    }
}
