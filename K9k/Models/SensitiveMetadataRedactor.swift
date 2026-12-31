import Foundation

/// Single precompiled, filesystem-free redactor shared across onboarding,
/// root diagnostics, Inspector, Pulse, Context Manager, and Image Scan views.
/// Strips PEM blocks (including truncated multiline bodies), URL credentials
/// across schemes, auth/cookie headers, JWTs, escaped/unescaped secret
/// assignments, APFS firmlinks, and case-insensitive home paths.
enum SensitiveMetadataRedactor: Sendable {
    static let redactedToken = "[REDACTED]"
    static let redactedPEM = "[REDACTED PEM]"

    private static let completePEMRegex = compile(#"(?s)-----BEGIN [A-Z0-9 ]+-----.*?-----END [A-Z0-9 ]+-----"#)
    private static let urlCredentialRegex = compile(#"(?i)([a-z][a-z0-9+.-]*://)([^/\s@]+)@"#)
    private static let quotedAuthRegex = compile(#"(?i)(["']?(?:authorization|proxy-authorization)["']?\s*[:=]\s*)(["'])(?:(?:Bearer|Basic|Token|Digest|Negotiate)\s+)?[^"'\r\n]+(\2)"#)
    private static let unquotedAuthRegex = compile(#"(?i)(\b(?:authorization|proxy-authorization)\s*[:=]\s*)(?!\[REDACTED(?: PEM)?\])(?:(?:Bearer|Basic|Token|Digest|Negotiate)\s+)?(?:\[REDACTED(?: PEM)?\]|[^\s,;'"&)}\]]+)"#)
    private static let cookieHeaderRegex = compile(#"(?i)(\b(?:set-)?cookie\s*[:=]\s*)(?!\[REDACTED(?: PEM)?\])[^\r\n]+"#)
    private static let standaloneAuthSchemeRegex = compile(#"(?i)\b(Bearer|Basic|Token|Digest)\s+([A-Za-z0-9._~+/=-]{4,})"#)
    private static let jwtRegex = compile(#"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*\.[A-Za-z0-9_-]*(?:\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)?\b"#)
    private static let escapedJSONSecretRegex = compile(#"(?i)(\\"(?:certificate-authority-data|client-certificate-data|client-key-data|client[-_]?key|refresh[-_]?token|access[-_]?token|session[-_]?token|aws[-_]?secret[-_]?access[-_]?key|client[-_]?secret|private[-_]?key|id[-_]?token|api[-_]?key|passphrase|password|passwd|secret|token)\\"\s*:\s*\\")(?:[^\\]|\\[^"])*(?:\\"|(?=$))"#)
    private static let quotedSecretRegex = compile(#"(?i)((?:(?<![A-Za-z0-9_-])|["'])(?:certificate-authority-data|client-certificate-data|client-key-data|client[-_]?key|refresh[-_]?token|access[-_]?token|session[-_]?token|aws[-_]?secret[-_]?access[-_]?key|client[-_]?secret|private[-_]?key|id[-_]?token|api[-_]?key|passphrase|password|passwd|secret|token)["']?\s*[:=]\s*)(["'])[^"'\r\n]+(\2)"#)
    private static let unquotedSecretRegex = compile(#"(?i)((?:(?<![A-Za-z0-9_-])|["'])(?:certificate-authority-data|client-certificate-data|client-key-data|client[-_]?key|refresh[-_]?token|access[-_]?token|session[-_]?token|aws[-_]?secret[-_]?access[-_]?key|client[-_]?secret|private[-_]?key|id[-_]?token|api[-_]?key|passphrase|password|passwd|secret|token)["']?\s*[:=]\s*)(?!\[REDACTED(?: PEM)?\])([^\s,;'"&)}\]]+)"#)
    private static let querySecretRegex = compile(#"(?i)([?&](?:token|access_token|id_token|api_key|apikey|password|secret|sig|signature|x-amz-credential|x-amz-signature)=)[^&\s]+"#)
    private static let genericHomePathRegex = compile(#"(?i)(?<![A-Za-z0-9_.-])(?:/System/Volumes/Data)?(?:/private)?/(?:Users|home)/(?:[^/\s"':;,)\]}.]|\.(?![\s"':;,)\]}]|$))+"#)
    private static let tempFolderRegex = compile(#"(?i)(?:/System/Volumes/Data)?(?:/private)?/var/folders/[^/\s:,;"']+/[^/\s:,;"']+/T/"#)
    private static let pemBodyLineRegex = compile(#"^[A-Za-z0-9+/=]{12,}$"#)

    private final class RegexCache: @unchecked Sendable {
        private let lock = NSLock()
        private let cache = NSCache<NSString, NSRegularExpression>()

        init(limit: Int) {
            cache.countLimit = limit
        }

        func object(forKey key: String) -> NSRegularExpression? {
            lock.lock(); defer { lock.unlock() }
            return cache.object(forKey: key as NSString)
        }

        func setObject(_ regex: NSRegularExpression, forKey key: String) {
            lock.lock(); defer { lock.unlock() }
            cache.setObject(regex, forKey: key as NSString)
        }
    }

    private static let homeRegexCache = RegexCache(limit: 32)

    static func defaultHomeDirectories() -> [String] {
        var candidates: [String] = []
        if let envHome = ProcessInfo.processInfo.environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envHome.isEmpty {
            candidates.append(envHome)
        }
        let accountHome = NSHomeDirectory().trimmingCharacters(in: .whitespacesAndNewlines)
        if !accountHome.isEmpty {
            candidates.append(accountHome)
        }
        return normalizeHomeDirectories(candidates)
    }

    static func redactPath(_ rawPath: String, homeDirectories: [String]? = nil) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return redactText(trimmed, homeDirectories: homeDirectories)
    }

    static func redactDiagnosticText(_ rawText: String, maxLength: Int = 600, homeDirectories: [String]? = nil) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var result = redactText(trimmed, homeDirectories: homeDirectories)
        result = abbreviateTempPaths(in: result)
        if result.count > maxLength {
            result = String(result.prefix(maxLength)) + "…"
        }
        return result
    }

    static func redactDiagnosticPath(_ rawPath: String, homeDirectories: [String]? = nil) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return abbreviateTempPaths(in: redactPath(trimmed, homeDirectories: homeDirectories))
    }

    static func redactText(_ rawText: String, homeDirectories: [String]? = nil) -> String {
        guard !rawText.isEmpty else { return "" }
        var text = rawText

        // 1. Complete PEM blocks, then truncated multiline PEM headers + body lines.
        text = replace(completePEMRegex, in: text, template: redactedPEM)
        text = redactTruncatedPEMBlocks(in: text)

        // 2. Embedded URL credentials across all schemes (including single-token userinfo).
        text = replace(urlCredentialRegex, in: text, template: "$1\(redactedToken)@")

        // 3. Authorization / Cookie headers and fields before standalone schemes.
        text = replace(quotedAuthRegex, in: text, template: "$1$2\(redactedToken)$3")
        text = replace(unquotedAuthRegex, in: text, template: "$1\(redactedToken)")
        text = replace(cookieHeaderRegex, in: text, template: "$1\(redactedToken)")

        // 4. Standalone auth schemes and JWT / JWE tokens.
        text = replace(standaloneAuthSchemeRegex, in: text, template: "$1 \(redactedToken)")
        text = replace(jwtRegex, in: text, template: redactedToken)

        // 5. Escaped JSON, quoted, unquoted, and query-string secret assignments.
        text = replace(escapedJSONSecretRegex, in: text, template: "$1\(redactedToken)\\\"")
        text = replace(quotedSecretRegex, in: text, template: "$1$2\(redactedToken)$3")
        text = replace(unquotedSecretRegex, in: text, template: "$1\(redactedToken)")
        text = replace(querySecretRegex, in: text, template: "$1\(redactedToken)")

        // 6. Explicit home directories (case-insensitive on APFS + firmlinks) and generic user paths.
        let homes = normalizeHomeDirectories(homeDirectories ?? defaultHomeDirectories())
        for home in homes {
            let regex = cachedHomeRegex(for: home)
            text = replace(regex, in: text, template: "~")
        }
        text = replace(genericHomePathRegex, in: text, template: "~")

        return text
    }

    static func abbreviateTempPaths(in rawText: String) -> String {
        var result = rawText
        let temp = NSTemporaryDirectory()
        if !temp.isEmpty && temp != "/" {
            let normalizedTemp = temp.hasSuffix("/") ? temp : temp + "/"
            result = result.replacingOccurrences(of: normalizedTemp, with: "<temp>/", options: .caseInsensitive)
        }
        return replace(tempFolderRegex, in: result, template: "<temp>/")
    }

    /// Consumes a `-----BEGIN ...-----` marker plus any subsequent PEM metadata
    /// (`Proc-Type:`, `DEK-Info:`) or base64 body lines when no matching `END`
    /// marker is present.
    private static func redactTruncatedPEMBlocks(in input: String) -> String {
        guard input.contains("-----BEGIN ") else { return input }
        let lines = input.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var output: [String] = []
        output.reserveCapacity(lines.count)
        var consumingBody = false

        for line in lines {
            let stripped = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if consumingBody {
                if stripped.isEmpty {
                    consumingBody = false
                    output.append(line)
                    continue
                }
                if stripped.hasPrefix("Proc-Type:") || stripped.hasPrefix("DEK-Info:") {
                    continue
                }
                let nsRange = NSRange(stripped.startIndex..<stripped.endIndex, in: stripped)
                if pemBodyLineRegex?.firstMatch(in: stripped, range: nsRange) != nil {
                    continue
                }
                consumingBody = false
            }

            if let beginRange = line.range(of: "-----BEGIN "),
               let endMarkerRange = line[beginRange.upperBound...].range(of: "-----") {
                let prefix = String(line[..<beginRange.lowerBound])
                output.append(prefix + redactedPEM)
                let after = String(line[endMarkerRange.upperBound...])
                // Handle double-escaped "\n" sequences inside single-line JSON strings.
                if after.contains("\\n") {
                    consumingBody = false
                } else {
                    consumingBody = true
                }
                continue
            }
            output.append(line)
        }
        return output.joined(separator: "\n")
    }

    private static func normalizeHomeDirectories(_ rawDirectories: [String]) -> [String] {
        var expanded = Set<String>()
        for raw in rawDirectories {
            var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            while cleaned.count > 1 && cleaned.hasSuffix("/") {
                cleaned.removeLast()
            }
            guard cleaned.count > 1 else { continue }
            expanded.insert(cleaned)
            if cleaned.hasPrefix("/System/Volumes/Data/") {
                let stripped = String(cleaned.dropFirst("/System/Volumes/Data".count))
                if stripped.count > 1 { expanded.insert(stripped) }
            } else if cleaned.hasPrefix("/Users/") || cleaned.hasPrefix("/home/") {
                expanded.insert("/System/Volumes/Data\(cleaned)")
            }
            if cleaned.hasPrefix("/private/var/") || cleaned.hasPrefix("/private/tmp/") || cleaned.hasPrefix("/private/Users/") {
                let stripped = String(cleaned.dropFirst("/private".count))
                if stripped.count > 1 { expanded.insert(stripped) }
            } else if cleaned.hasPrefix("/var/") || cleaned.hasPrefix("/tmp/") || cleaned.hasPrefix("/Users/") {
                expanded.insert("/private\(cleaned)")
            }
        }
        return expanded.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
    }

    private static func cachedHomeRegex(for home: String) -> NSRegularExpression? {
        if let cached = homeRegexCache.object(forKey: home) {
            return cached
        }
        let escaped = NSRegularExpression.escapedPattern(for: home)
        let pattern = #"(?i)(?<![A-Za-z0-9_.-])"# + escaped + #"(?=/|[\s"':;,)\]}]|$|\.(?![A-Za-z0-9_.-]))"#
        guard let regex = compile(pattern) else { return nil }
        homeRegexCache.setObject(regex, forKey: home)
        return regex
    }

    private static func compile(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern)
    }

    private static func replace(_ regex: NSRegularExpression?, in input: String, template: String) -> String {
        guard let regex else { return input }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }
}
