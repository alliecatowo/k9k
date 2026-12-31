import AppKit
import Foundation

/// Writes text to the system pasteboard, optionally marking the entry as
/// concealed and transient so clipboard managers avoid persisting sensitive
/// Kubernetes manifests, diffs, or Secret values.
enum SensitivePasteboard {
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static func copy(_ value: String, concealed: Bool) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
        if concealed {
            pasteboard.setData(Data(), forType: concealedType)
            pasteboard.setData(Data(), forType: transientType)
        }
    }
}
