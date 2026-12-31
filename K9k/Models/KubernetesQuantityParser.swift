import Foundation

/// Full Kubernetes `resource.Quantity` parser supporting binary IEC suffixes
/// (`Ki`..`Ei`), decimal SI suffixes (`n`, `u`, `m`, `k`, `M`, `G`, `T`, `P`, `E`),
/// plain integers/floats, and scientific notation.
enum KubernetesQuantityParser: Sendable {
    private static let binaryMultipliers: [(suffix: String, factor: Double)] = [
        ("Ki", 1_024),
        ("Mi", pow(1_024, 2)),
        ("Gi", pow(1_024, 3)),
        ("Ti", pow(1_024, 4)),
        ("Pi", pow(1_024, 5)),
        ("Ei", pow(1_024, 6)),
    ]

    private static let decimalMultipliers: [(suffix: String, factor: Double)] = [
        ("n", 1e-9),
        ("u", 1e-6),
        ("m", 1e-3),
        ("k", 1e3),
        ("M", 1e6),
        ("G", 1e9),
        ("T", 1e12),
        ("P", 1e15),
        ("E", 1e18),
    ]

    /// Parses a Kubernetes quantity string into base units (cores for CPU, bytes for memory).
    /// Returns `0` for `nil`, empty, non-numeric, or non-finite values.
    static func baseValue(_ rawValue: String?) -> Double {
        guard let rawValue else { return 0 }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }

        for (suffix, factor) in binaryMultipliers where trimmed.hasSuffix(suffix) {
            let numeric = String(trimmed.dropLast(suffix.count))
            guard let parsed = Double(numeric), parsed.isFinite else { return 0 }
            let result = parsed * factor
            return result.isFinite ? result : 0
        }

        for (suffix, factor) in decimalMultipliers where trimmed.hasSuffix(suffix) {
            let numeric = String(trimmed.dropLast(suffix.count))
            guard let parsed = Double(numeric), parsed.isFinite else { return 0 }
            let result = parsed * factor
            return result.isFinite ? result : 0
        }

        guard let parsed = Double(trimmed), parsed.isFinite else { return 0 }
        return parsed
    }

    static func cpuMillicores(_ rawValue: String?) -> Double {
        baseValue(rawValue) * 1_000
    }

    static func memoryMiB(_ rawValue: String?) -> Double {
        baseValue(rawValue) / 1_048_576
    }
}
