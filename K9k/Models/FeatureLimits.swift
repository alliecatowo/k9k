import Foundation

/// Centralized size, timeout, and polling limits shared across operational
/// SwiftUI views so client-side guards stay consistent and easy to audit.
enum FeatureLimits {
    static let maxManifestWorkspaceBytes = 8 * 1024 * 1024
    static let maxHelmConfigBytes = 1 << 20
    static let maxHelmChartBytes = 8 << 20
    static let maxHelmValuesBytes = 1 << 20
    static let maxPodTransferBytes: UInt64 = 1 << 30
    static let maxPodTransferStderrBytes = 16 * 1024
    static let maxPluginOutputBytes = 1 << 20
    static let pluginTimeoutSeconds: TimeInterval = 120
    static let maxBenchmarkResponseBytes = 4 * 1024 * 1024
    static let maxSyntaxHighlightBytes = 256 * 1024
    static let relationshipRefreshInterval: Duration = .seconds(20)
    static let maxImageScanJSONBytes = 16 * 1024 * 1024
    static let maxImageScanRawOutputBytes = 512 * 1024
    static let imageScanTimeoutSeconds: TimeInterval = 120
}

/// Reads local files only after verifying they are non-symlink regular files
/// within an explicit byte budget, preventing unbounded main-thread allocation
/// or blocking reads from FIFOs/device nodes.
enum BoundedFileReader {
    static func readRegularFile(at url: URL, maxBytes: Int) throws -> Data {
        guard maxBytes >= 0 else {
            throw CocoaError(.fileReadTooLarge, userInfo: [NSFilePathErrorKey: url.path])
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isSymbolicLink != true else {
            throw CocoaError(
                .fileReadNoPermission,
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSLocalizedDescriptionKey: "Refusing to read symbolic link: \(url.lastPathComponent)",
                ]
            )
        }
        guard values.isRegularFile == true else {
            throw CocoaError(
                .fileReadUnsupportedScheme,
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSLocalizedDescriptionKey: "Only regular files can be read: \(url.lastPathComponent)",
                ]
            )
        }
        if let fileSize = values.fileSize, fileSize > maxBytes {
            throw CocoaError(
                .fileReadTooLarge,
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSLocalizedDescriptionKey: "\(url.lastPathComponent) exceeds the \(maxBytes)-byte limit.",
                ]
            )
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // Guard against file growth between stat and read.
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else {
            throw CocoaError(
                .fileReadTooLarge,
                userInfo: [
                    NSFilePathErrorKey: url.path,
                    NSLocalizedDescriptionKey: "\(url.lastPathComponent) exceeds the \(maxBytes)-byte limit.",
                ]
            )
        }
        return data
    }
}
