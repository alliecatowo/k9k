import Foundation

/// Validates a single shell executable token passed directly as `argv[0]` to
/// Kubernetes exec (never interpreted through a local shell).
enum ExecShellValidator {
    static func validatedProgram(_ input: String) -> String? {
        guard !input.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        let program = input.trimmingCharacters(in: .whitespaces)
        guard !program.isEmpty else { return nil }
        guard !program.hasPrefix("-") else { return nil }
        guard !program.contains(where: { $0.isWhitespace }) else { return nil }
        return program
    }
}

/// Validates host aliases/targets and ports before passing `-- <target>` to `/usr/bin/ssh`.
enum HostSSHValidator {
    static func validationMessage(target: String, port: String) -> String? {
        guard !target.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return "The SSH target may not contain control characters."
        }
        let trimmed = target.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "Enter an SSH config alias or user@host target." }
        guard !trimmed.hasPrefix("-") else {
            return "The SSH target may not start with '-'."
        }
        guard !trimmed.contains("/") else {
            return "Enter a host or SSH config alias (ssh:// URIs and paths are not allowed)."
        }
        guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return "The SSH target must be one host or config alias without spaces."
        }
        // Reject unbracketed ':' so OpenSSH URI/port syntax cannot override `-p`.
        if trimmed.contains(":") && !(trimmed.contains("[") && trimmed.contains("]")) {
            return "Specify the port in the Port field rather than inside the SSH target."
        }
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPort.isEmpty || (Int(trimmedPort).map { (1...65_535).contains($0) } ?? false) else {
            return "Port must be a number from 1 through 65535."
        }
        return nil
    }
}
