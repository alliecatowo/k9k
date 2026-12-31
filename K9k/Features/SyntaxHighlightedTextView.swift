import AppKit
import SwiftUI

/// Linear-time, backtracking-free syntax highlighter backing both read-only
/// inspection views and the AppKit-backed YAML editor. Tokenization operates
/// directly on UTF-16 code units and caps work at
/// `FeatureLimits.maxSyntaxHighlightBytes` so huge manifests or base64 Secrets
/// can never stall the main thread.
enum SyntaxHighlighter {
    enum TokenKind: Equatable {
        case key
        case string
        case number
        case keyword
        case comment
        case addition
        case deletion

        var color: NSColor {
            switch self {
            case .key: .systemTeal
            case .string: .systemOrange
            case .number: .systemBlue
            case .keyword: .systemPurple
            case .comment: .secondaryLabelColor
            case .addition: .systemGreen
            case .deletion: .systemRed
            }
        }
    }

    struct Token: Equatable {
        let range: NSRange
        let kind: TokenKind
    }

    static func monoFont() -> NSFont {
        NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
    }

    static func tokenize(_ text: String, language: SyntaxHighlightedTextView.Language) -> [Token] {
        guard language != .plain else { return [] }
        guard text.utf8.count <= FeatureLimits.maxSyntaxHighlightBytes else { return [] }
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        switch language {
        case .plain:
            return []
        case .diff:
            return tokenizeDiff(units)
        case .json:
            return tokenizeJSON(units)
        case .yaml:
            return tokenizeYAML(units)
        }
    }

    static func attributedString(for text: String, language: SyntaxHighlightedTextView.Language) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: monoFont(),
            .foregroundColor: NSColor.labelColor,
        ])
        let fullLength = (text as NSString).length
        for token in tokenize(text, language: language) {
            let end = token.range.location + token.range.length
            guard token.range.location >= 0, end <= fullLength, token.range.length > 0 else { continue }
            result.addAttribute(.foregroundColor, value: token.kind.color, range: token.range)
        }
        return result
    }

    /// Updates only `.font` and `.foregroundColor` attributes in place so
    /// AppKit typing undo coalescing, IME composition, selection, and scroll
    /// position stay intact.
    static func applyInPlace(to storage: NSTextStorage, language: SyntaxHighlightedTextView.Language) {
        let fullRange = NSRange(location: 0, length: storage.length)
        guard fullRange.length > 0 else { return }
        let tokens = tokenize(storage.string, language: language)
        storage.beginEditing()
        storage.addAttributes([
            .font: monoFont(),
            .foregroundColor: NSColor.labelColor,
        ], range: fullRange)
        for token in tokens {
            let end = token.range.location + token.range.length
            guard token.range.location >= 0, end <= fullRange.length, token.range.length > 0 else { continue }
            storage.addAttribute(.foregroundColor, value: token.kind.color, range: token.range)
        }
        storage.endEditing()
    }

    // MARK: - Scanners

    private static func tokenizeDiff(_ u: [UInt16]) -> [Token] {
        var tokens: [Token] = []
        var i = 0
        let n = u.count
        while i < n {
            let lineStart = i
            while i < n && u[i] != 0x0A { i += 1 }
            let lineLen = i - lineStart
            if lineLen > 0 {
                let c0 = u[lineStart]
                let range = NSRange(location: lineStart, length: lineLen)
                if startsWithASCII(u, at: lineStart, end: i, "+++")
                    || startsWithASCII(u, at: lineStart, end: i, "---")
                    || startsWithASCII(u, at: lineStart, end: i, "diff --git")
                    || startsWithASCII(u, at: lineStart, end: i, "index ") {
                    tokens.append(Token(range: range, kind: .comment))
                } else if startsWithASCII(u, at: lineStart, end: i, "@@") {
                    tokens.append(Token(range: range, kind: .keyword))
                } else if c0 == 0x2B { // '+'
                    tokens.append(Token(range: range, kind: .addition))
                } else if c0 == 0x2D { // '-'
                    tokens.append(Token(range: range, kind: .deletion))
                }
            }
            if i < n && u[i] == 0x0A { i += 1 }
        }
        return tokens
    }

    private static func tokenizeJSON(_ u: [UInt16]) -> [Token] {
        var tokens: [Token] = []
        var i = 0
        let n = u.count
        while i < n {
            let c = u[i]
            if c == 0x22 { // '"'
                let start = i
                i += 1
                while i < n {
                    if u[i] == 0x5C { // '\'
                        i += 2
                        continue
                    }
                    if u[i] == 0x22 {
                        i += 1
                        break
                    }
                    if u[i] == 0x0A { break }
                    i += 1
                }
                let end = min(i, n)
                var peek = end
                while peek < n && isInlineWhitespace(u[peek]) { peek += 1 }
                let kind: TokenKind = (peek < n && u[peek] == 0x3A) ? .key : .string
                tokens.append(Token(range: NSRange(location: start, length: end - start), kind: kind))
            } else if c == 0x2D || c == 0x2B || isASCIIDigit(c) {
                let prevIsIdent = i > 0 && isIdentifierChar(u[i - 1])
                if !prevIsIdent, let numEnd = scanNumber(u, from: i, end: n) {
                    tokens.append(Token(range: NSRange(location: i, length: numEnd - i), kind: .number))
                    i = numEnd
                } else {
                    i += 1
                }
            } else if isASCIIAlpha(c) {
                let start = i
                while i < n && isIdentifierChar(u[i]) { i += 1 }
                let prevIsIdent = start > 0 && isIdentifierChar(u[start - 1])
                if !prevIsIdent && isKeywordLiteral(u, start: start, end: i) {
                    tokens.append(Token(range: NSRange(location: start, length: i - start), kind: .keyword))
                }
            } else {
                i += 1
            }
        }
        return tokens
    }

    private static func tokenizeYAML(_ u: [UInt16]) -> [Token] {
        var tokens: [Token] = []
        var i = 0
        let n = u.count
        while i < n {
            let lineStart = i
            var lineEnd = i
            while lineEnd < n && u[lineEnd] != 0x0A { lineEnd += 1 }
            tokenizeYAMLLine(u, start: lineStart, end: lineEnd, into: &tokens)
            i = lineEnd < n ? lineEnd + 1 : n
        }
        return tokens
    }

    private static func tokenizeYAMLLine(_ u: [UInt16], start: Int, end: Int, into tokens: inout [Token]) {
        var i = start
        while i < end && isInlineWhitespace(u[i]) { i += 1 }
        guard i < end else { return }

        // Whole-line comment.
        if u[i] == 0x23 { // '#'
            tokens.append(Token(range: NSRange(location: i, length: end - i), kind: .comment))
            return
        }

        // Skip leading sequence dash ("- ").
        if u[i] == 0x2D && (i + 1 == end || isInlineWhitespace(u[i + 1])) {
            i += 1
            while i < end && isInlineWhitespace(u[i]) { i += 1 }
            guard i < end else { return }
            if u[i] == 0x23 {
                tokens.append(Token(range: NSRange(location: i, length: end - i), kind: .comment))
                return
            }
        }

        // Detect mapping key before scanning value portion.
        let keyStart = i
        var scan = i
        var inSingle = false
        var inDouble = false
        var keyEnd: Int?
        var commentStart: Int?
        while scan < end {
            let ch = u[scan]
            if inDouble {
                if ch == 0x5C {
                    scan += 2
                    continue
                }
                if ch == 0x22 { inDouble = false }
            } else if inSingle {
                if ch == 0x27 {
                    if scan + 1 < end && u[scan + 1] == 0x27 {
                        scan += 2
                        continue
                    }
                    inSingle = false
                }
            } else {
                if ch == 0x22 {
                    inDouble = true
                } else if ch == 0x27 {
                    inSingle = true
                } else if ch == 0x23 && (scan == keyStart || isInlineWhitespace(u[scan - 1])) {
                    commentStart = scan
                    break
                } else if ch == 0x3A && (scan + 1 == end || isInlineWhitespace(u[scan + 1])) {
                    keyEnd = scan
                    break
                }
            }
            scan += 1
        }

        var valueStart = i
        let codeEnd = commentStart ?? end
        if let keyEnd, keyEnd > keyStart {
            tokens.append(Token(range: NSRange(location: keyStart, length: keyEnd - keyStart), kind: .key))
            valueStart = min(keyEnd + 1, codeEnd)
        }

        // Scan value portion (handles quotes, anchors/aliases, booleans/null, numbers, inline comment).
        var p = valueStart
        while p < end {
            let ch = u[p]
            if ch == 0x23 && (p == start || isInlineWhitespace(u[p - 1])) {
                tokens.append(Token(range: NSRange(location: p, length: end - p), kind: .comment))
                break
            }
            if ch == 0x22 { // double-quoted string
                let s = p
                p += 1
                while p < end {
                    if u[p] == 0x5C { p += 2; continue }
                    if u[p] == 0x22 { p += 1; break }
                    p += 1
                }
                tokens.append(Token(range: NSRange(location: s, length: min(p, end) - s), kind: .string))
                continue
            }
            if ch == 0x27 { // single-quoted string
                let s = p
                p += 1
                while p < end {
                    if u[p] == 0x27 {
                        if p + 1 < end && u[p + 1] == 0x27 { p += 2; continue }
                        p += 1
                        break
                    }
                    p += 1
                }
                tokens.append(Token(range: NSRange(location: s, length: min(p, end) - s), kind: .string))
                continue
            }
            if (ch == 0x26 || ch == 0x2A) && (p == valueStart || isInlineWhitespace(u[p - 1])) { // &anchor / *alias
                let s = p
                p += 1
                while p < end && isAnchorChar(u[p]) { p += 1 }
                if p > s + 1 {
                    tokens.append(Token(range: NSRange(location: s, length: p - s), kind: .keyword))
                    continue
                }
            }
            if ch == 0x7E && (p == valueStart || isInlineWhitespace(u[p - 1])) && (p + 1 == end || isInlineWhitespace(u[p + 1]) || u[p + 1] == 0x2C) {
                tokens.append(Token(range: NSRange(location: p, length: 1), kind: .keyword))
                p += 1
                continue
            }
            if ch == 0x2D || ch == 0x2B || isASCIIDigit(ch) {
                let prevIsIdent = p > start && isIdentifierChar(u[p - 1])
                if !prevIsIdent, let numEnd = scanNumber(u, from: p, end: end) {
                    tokens.append(Token(range: NSRange(location: p, length: numEnd - p), kind: .number))
                    p = numEnd
                    continue
                }
            }
            if isASCIIAlpha(ch) {
                let s = p
                while p < end && isIdentifierChar(u[p]) { p += 1 }
                let prevIsIdent = s > start && isIdentifierChar(u[s - 1])
                if !prevIsIdent && isKeywordLiteral(u, start: s, end: p) {
                    tokens.append(Token(range: NSRange(location: s, length: p - s), kind: .keyword))
                }
                continue
            }
            p += 1
        }
    }

    private static func scanNumber(_ u: [UInt16], from start: Int, end: Int) -> Int? {
        var i = start
        if i < end && (u[i] == 0x2D || u[i] == 0x2B) { i += 1 }
        let digitsStart = i
        while i < end && isASCIIDigit(u[i]) { i += 1 }
        guard i > digitsStart else { return nil }
        if i < end && u[i] == 0x2E { // '.'
            let fracStart = i + 1
            var j = fracStart
            while j < end && isASCIIDigit(u[j]) { j += 1 }
            if j > fracStart { i = j }
        }
        if i < end && (u[i] == 0x65 || u[i] == 0x45) { // 'e' / 'E'
            var j = i + 1
            if j < end && (u[j] == 0x2B || u[j] == 0x2D) { j += 1 }
            let expStart = j
            while j < end && isASCIIDigit(u[j]) { j += 1 }
            if j > expStart { i = j }
        }
        if i < end && isIdentifierChar(u[i]) { return nil }
        return i
    }

    private static func isInlineWhitespace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0D }
    private static func isASCIIDigit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }
    private static func isASCIIAlpha(_ c: UInt16) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) }
    private static func isIdentifierChar(_ c: UInt16) -> Bool { isASCIIAlpha(c) || isASCIIDigit(c) || c == 0x5F }
    private static func isAnchorChar(_ c: UInt16) -> Bool { isIdentifierChar(c) || c == 0x2D }

    private static func startsWithASCII(_ u: [UInt16], at start: Int, end: Int, _ prefix: StaticString) -> Bool {
        let len = prefix.utf8CodeUnitCount
        guard end - start >= len else { return false }
        return prefix.withUTF8Buffer { buf in
            for offset in 0..<len {
                if u[start + offset] != UInt16(buf[offset]) { return false }
            }
            return true
        }
    }

    private static func isKeywordLiteral(_ u: [UInt16], start: Int, end: Int) -> Bool {
        let len = end - start
        guard len == 4 || len == 5 else { return false }
        return equalsASCII(u, start: start, end: end, "true")
            || equalsASCII(u, start: start, end: end, "false")
            || equalsASCII(u, start: start, end: end, "null")
    }

    private static func equalsASCII(_ u: [UInt16], start: Int, end: Int, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard end - start == len else { return false }
        return literal.withUTF8Buffer { buf in
            for offset in 0..<len {
                if u[start + offset] != UInt16(buf[offset]) { return false }
            }
            return true
        }
    }
}

/// A deliberately small, dependency-free read-only source viewer for
/// Kubernetes data (JSON, YAML, unified diffs, and plain text).
struct SyntaxHighlightedTextView: NSViewRepresentable {
    enum Language: Equatable {
        case json, yaml, diff, plain

        var accessibilityDescription: String {
            switch self {
            case .json: "Read-only JSON viewer"
            case .yaml: "Read-only YAML viewer"
            case .diff: "Read-only unified diff viewer"
            case .plain: "Read-only plain text viewer"
            }
        }
    }

    let source: String
    let language: Language
    var accessibilityLabel: String? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.isHorizontallyResizable = true
        textView.textContainerInset = NSSize(width: 14, height: 14)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.typingAttributes = [.font: SyntaxHighlighter.monoFont(), .foregroundColor: NSColor.labelColor]
        textView.setAccessibilityLabel(accessibilityLabel ?? language.accessibilityDescription)
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.setAccessibilityLabel(accessibilityLabel ?? language.accessibilityDescription)
        if context.coordinator.lastSource == source && context.coordinator.lastLanguage == language {
            return
        }
        context.coordinator.lastSource = source
        context.coordinator.lastLanguage = language
        let highlighted = SyntaxHighlighter.attributedString(for: source, language: language)
        textView.textStorage?.setAttributedString(highlighted)
    }

    @MainActor
    final class Coordinator {
        var lastSource: String?
        var lastLanguage: Language?
    }
}

/// An AppKit-backed plain-text/YAML editor that preserves native undo
/// coalescing, IME composition, selection, and copy/paste while applying
/// linear-time syntax coloring in place.
struct SyntaxHighlightingEditor: NSViewRepresentable {
    @Binding var source: String
    let language: SyntaxHighlightedTextView.Language
    var isEditable = true
    var accessibilityLabel: String? = nil

    func makeCoordinator() -> Coordinator { Coordinator(source: $source, language: language) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isHorizontallyResizable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 14, height: 14)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.typingAttributes = [.font: SyntaxHighlighter.monoFont(), .foregroundColor: NSColor.labelColor]
        textView.setAccessibilityLabel(accessibilityLabel ?? defaultAccessibilityLabel)
        textView.textStorage?.setAttributedString(SyntaxHighlighter.attributedString(for: source, language: language))
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        let languageChanged = context.coordinator.language != language
        context.coordinator.sourceBinding = $source
        context.coordinator.language = language
        textView.isEditable = isEditable
        textView.setAccessibilityLabel(accessibilityLabel ?? defaultAccessibilityLabel)
        guard !context.coordinator.isHighlighting else { return }
        if textView.string != source {
            context.coordinator.replaceContents(of: textView, with: source)
        } else if languageChanged, let storage = textView.textStorage {
            context.coordinator.rehighlightInPlace(storage)
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.delegate = nil
    }

    private var defaultAccessibilityLabel: String {
        switch language {
        case .json: "JSON editor"
        case .yaml: "YAML editor"
        case .diff: "Diff editor"
        case .plain: "Plain text editor"
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var sourceBinding: Binding<String>
        var language: SyntaxHighlightedTextView.Language
        var isHighlighting = false

        init(source: Binding<String>, language: SyntaxHighlightedTextView.Language) {
            sourceBinding = source
            self.language = language
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView, !isHighlighting else { return }
            // Leave IME/dead-key composition untouched until committed.
            if textView.hasMarkedText() { return }
            sourceBinding.wrappedValue = textView.string
            if let storage = textView.textStorage {
                rehighlightInPlace(storage)
            }
        }

        func rehighlightInPlace(_ storage: NSTextStorage) {
            isHighlighting = true
            SyntaxHighlighter.applyInPlace(to: storage, language: language)
            isHighlighting = false
        }

        func replaceContents(of textView: NSTextView, with text: String) {
            let selectedRanges = textView.selectedRanges
            isHighlighting = true
            textView.textStorage?.setAttributedString(SyntaxHighlighter.attributedString(for: text, language: language))
            let maxLen = (text as NSString).length
            let clamped = selectedRanges.map { value -> NSValue in
                let range = value.rangeValue
                let loc = min(max(0, range.location), maxLen)
                let len = min(max(0, range.length), maxLen - loc)
                return NSValue(range: NSRange(location: loc, length: len))
            }
            if !clamped.isEmpty {
                textView.selectedRanges = clamped
            }
            isHighlighting = false
        }
    }
}
