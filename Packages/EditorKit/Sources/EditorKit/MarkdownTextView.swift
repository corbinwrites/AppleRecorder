import AppKit
import SwiftUI
import Theme

public struct MarkdownTextView: NSViewRepresentable {
    @Binding public var text: String
    public var theme: Theme?
    public var fontName: String?
    public var fontSize: Double

    public init(text: Binding<String>, theme: Theme?, fontName: String?, fontSize: Double) {
        self._text = text
        self.theme = theme
        self.fontName = fontName
        self.fontSize = fontSize
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true

        let textView = MarkdownNSTextView(frame: .zero)
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.usesFindBar = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 24, height: 20)
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        scrollView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        context.coordinator.textView = textView
        textView.string = text
        context.coordinator.applyStyling(to: textView)
        return scrollView
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(
            width: proposal.width ?? 600,
            height: proposal.height ?? 400
        )
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        if textView.string != text && !textView.hasMarkedText() {
            let selected = textView.selectedRange()
            textView.string = text
            let clamped = NSRange(location: min(selected.location, (text as NSString).length), length: 0)
            textView.setSelectedRange(clamped)
        }
        context.coordinator.applyStylingIfNeeded(to: textView)
        let bg = context.coordinator.canvasColor()
        if scrollView.backgroundColor != bg {
            scrollView.backgroundColor = bg
        }
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownTextView
        weak var textView: MarkdownNSTextView?
        private var isStyling = false
        private var lastStyleKey: StyleKey?

        private struct StyleKey: Equatable {
            var text: String
            var themeID: String?
            var fontName: String?
            var fontSize: Double
        }

        init(_ parent: MarkdownTextView) {
            self.parent = parent
        }

        public func textDidChange(_ notification: Notification) {
            guard !isStyling, let textView, !textView.hasMarkedText() else { return }
            let current = textView.string
            if parent.text != current {
                parent.text = current
            }
            applyStyling(to: textView)
        }

        func applyStylingIfNeeded(to textView: NSTextView) {
            let key = StyleKey(
                text: textView.string,
                themeID: parent.theme?.id,
                fontName: parent.fontName,
                fontSize: parent.fontSize
            )
            guard key != lastStyleKey else { return }
            applyStyling(to: textView)
        }

        func canvasColor() -> NSColor {
            if let theme = parent.theme, let rgb = parseHex(theme.canvas) {
                return nsColor(rgb)
            }
            return .textBackgroundColor
        }

        func applyStyling(to textView: NSTextView) {
            guard !textView.hasMarkedText(), let storage = textView.textStorage else { return }
            lastStyleKey = StyleKey(
                text: textView.string,
                themeID: parent.theme?.id,
                fontName: parent.fontName,
                fontSize: parent.fontSize
            )
            isStyling = true
            defer { isStyling = false }

            let source = textView.string
            let fullRange = NSRange(location: 0, length: (source as NSString).length)
            let baseFont = resolvedBaseFont()
            let isMono = baseFont.isFixedPitch
            let inkColor = resolvedColor(parent.theme?.ink, fallback: .labelColor)
            let mutedColor = resolvedColor(parent.theme?.mutedInk, fallback: .secondaryLabelColor)
            let markerColor = resolvedColor(parent.theme?.marker, fallback: .secondaryLabelColor)
            let accentColor = resolvedColor(parent.theme?.accent, fallback: .controlAccentColor)
            let linkColor = resolvedColor(parent.theme?.link, fallback: .linkColor)
            let quoteColor = resolvedColor(parent.theme?.quote, fallback: .secondaryLabelColor)
            let tagColor = resolvedColor(parent.theme?.tag, fallback: .controlAccentColor)
            let codeBgColor = resolvedColor(parent.theme?.codeBg, fallback: NSColor.quaternaryLabelColor)
            let selectionColor = resolvedSelectionColor(parent.theme?.selection)

            textView.backgroundColor = canvasColor()
            textView.insertionPointColor = accentColor

            storage.beginEditing()
            storage.setAttributes([
                .font: baseFont,
                .foregroundColor: inkColor
            ], range: fullRange)

            let spans = MarkdownTokenizer.tokenize(source)
            for span in spans {
                let nsRange = span.range
                guard nsRange.location != NSNotFound,
                      nsRange.location + nsRange.length <= fullRange.length else { continue }
                switch span.kind {
                case .heading(let level):
                    let scale = HeadingScale.scale(level: level, monospaced: isMono)
                    let size = parent.fontSize * scale
                    var font = NSFont(descriptor: baseFont.fontDescriptor, size: size) ?? NSFont.systemFont(ofSize: size)
                    if HeadingScale.isBold(level: level, monospaced: isMono) {
                        font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                    }
                    let color: NSColor
                    if let hex = parent.theme?.headings[safe: level - 1] {
                        color = resolvedColor(hex, fallback: inkColor)
                    } else {
                        color = inkColor
                    }
                    storage.addAttributes([.font: font, .foregroundColor: color], range: nsRange)

                case .headingMarker, .marker, .frontmatter, .rule, .fence, .quoteMarker, .linkURL:
                    storage.addAttribute(.foregroundColor, value: markerColor, range: nsRange)

                case .bold:
                    let bold = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
                    storage.addAttribute(.font, value: bold, range: nsRange)
                    if let strongHex = parent.theme?.strong {
                        storage.addAttribute(.foregroundColor, value: resolvedColor(strongHex, fallback: inkColor), range: nsRange)
                    }

                case .italic:
                    storage.addAttribute(.font, value: italicOrObliqueFont(from: baseFont), range: nsRange)

                case .boldItalic:
                    let bold = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
                    storage.addAttribute(.font, value: italicOrObliqueFont(from: bold), range: nsRange)

                case .strike:
                    storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: nsRange)
                    storage.addAttribute(.foregroundColor, value: mutedColor, range: nsRange)

                case .highlight:
                    storage.addAttribute(.backgroundColor, value: selectionColor, range: nsRange)

                case .inlineCode, .codeBlock:
                    let mono = NSFont.monospacedSystemFont(ofSize: parent.fontSize, weight: .regular)
                    storage.addAttributes([.font: mono, .backgroundColor: codeBgColor], range: nsRange)

                case .quote:
                    storage.addAttribute(.foregroundColor, value: quoteColor, range: nsRange)

                case .linkText:
                    storage.addAttributes([
                        .foregroundColor: linkColor,
                        .underlineStyle: NSUnderlineStyle.single.rawValue
                    ], range: nsRange)

                case .listMarker, .taskBox:
                    storage.addAttribute(.foregroundColor, value: accentColor, range: nsRange)

                case .tag:
                    storage.addAttribute(.foregroundColor, value: tagColor, range: nsRange)
                }
            }
            storage.endEditing()
        }

        private func resolvedBaseFont() -> NSFont {
            let size = CGFloat(parent.fontSize)
            if let name = parent.fontName, !name.isEmpty, let custom = NSFont(name: name, size: size) {
                return custom
            }
            return NSFont.systemFont(ofSize: size)
        }

        private func italicOrObliqueFont(from font: NSFont) -> NSFont {
            let converted = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            if converted != font { return converted }
            let matrix = AffineTransform(m11: 1, m12: 0, m21: 0.2, m22: 1, tX: 0, tY: 0)
            let descriptor = font.fontDescriptor.withMatrix(matrix)
            return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        }

        private func resolvedColor(_ hex: String?, fallback: NSColor) -> NSColor {
            guard let hex, let rgb = parseHex(hex) else { return fallback }
            return nsColor(rgb)
        }

        private func resolvedSelectionColor(_ hex: String?) -> NSColor {
            if let hex, hex.count == 9, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) {
                let r = CGFloat((value >> 24) & 0xFF) / 255.0
                let g = CGFloat((value >> 16) & 0xFF) / 255.0
                let b = CGFloat((value >> 8) & 0xFF) / 255.0
                let a = CGFloat(value & 0xFF) / 255.0
                return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
            }
            if let hex, let rgb = parseHex(hex) {
                return nsColor(rgb).withAlphaComponent(0.35)
            }
            return NSColor.selectedTextBackgroundColor
        }

        private func nsColor(_ rgb: RGB) -> NSColor {
            NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
        }
    }
}

final class MarkdownNSTextView: NSTextView {
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers ?? ""

        // Return
        if event.keyCode == 36 {
            if flags == .command {
                toggleTaskOnCurrentLine()
                return
            }
            if flags.isEmpty && handleListReturn() {
                return
            }
        }

        // Tab / Shift-Tab
        if event.keyCode == 48 {
            if flags.isEmpty && handleListIndent(outdent: false) { return }
            if flags == .shift && handleListIndent(outdent: true) { return }
        }

        // Cmd+B / Cmd+I / Cmd+K
        if flags == .command {
            if chars == "b" { wrapSelection(prefix: "**", suffix: "**"); return }
            if chars == "i" { wrapSelection(prefix: "*", suffix: "*"); return }
            if chars == "k" { wrapSelection(prefix: "[", suffix: "](url)"); return }
        }

        // Opt+Cmd+1...6 heading levels
        if flags == [.option, .command], let level = Int(chars), (1...6).contains(level) {
            setHeading(level: level)
            return
        }

        super.keyDown(with: event)
    }

    private func currentLineRange() -> NSRange {
        let ns = string as NSString
        return ns.lineRange(for: NSRange(location: selectedRange().location, length: 0))
    }

    private func handleListReturn() -> Bool {
        let ns = string as NSString
        let sel = selectedRange()
        guard sel.length == 0 else { return false }
        let lineRange = ns.lineRange(for: sel)
        let line = ns.substring(with: lineRange).trimmingCharacters(in: .newlines)
        switch ListContinuation.onEnter(line: line) {
        case .insert(let insertion):
            replaceViaUndo(range: sel, with: insertion)
            return true
        case .exitList:
            replaceViaUndo(range: lineRange, with: lineRange.location + lineRange.length < ns.length ? "\n" : "")
            return true
        case .none:
            return false
        }
    }

    private func handleListIndent(outdent: Bool) -> Bool {
        let ns = string as NSString
        let lineRange = currentLineRange()
        let rawLine = ns.substring(with: lineRange)
        let hasNewline = rawLine.hasSuffix("\n")
        let line = hasNewline ? String(rawLine.dropLast()) : rawLine
        guard line.range(of: #"^ *([-*+]|\d+[.)]|>) "#, options: .regularExpression) != nil else {
            return false
        }
        let updated = outdent ? ListContinuation.outdent(line) : ListContinuation.indent(line)
        replaceViaUndo(range: lineRange, with: updated + (hasNewline ? "\n" : ""))
        return true
    }

    private func toggleTaskOnCurrentLine() {
        let ns = string as NSString
        let lineRange = currentLineRange()
        let rawLine = ns.substring(with: lineRange)
        let hasNewline = rawLine.hasSuffix("\n")
        let line = hasNewline ? String(rawLine.dropLast()) : rawLine
        let updated = TaskToggle.toggle(line: line)
        replaceViaUndo(range: lineRange, with: updated + (hasNewline ? "\n" : ""))
    }

    private func wrapSelection(prefix: String, suffix: String) {
        let sel = selectedRange()
        let selected = (string as NSString).substring(with: sel)
        replaceViaUndo(range: sel, with: prefix + selected + suffix)
    }

    private func setHeading(level: Int) {
        let ns = string as NSString
        let lineRange = currentLineRange()
        let rawLine = ns.substring(with: lineRange)
        let hasNewline = rawLine.hasSuffix("\n")
        let line = hasNewline ? String(rawLine.dropLast()) : rawLine
        let stripped = line.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
        let updated = String(repeating: "#", count: level) + " " + stripped
        replaceViaUndo(range: lineRange, with: updated + (hasNewline ? "\n" : ""))
    }

    private func replaceViaUndo(range: NSRange, with replacement: String) {
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + (replacement as NSString).length, length: 0))
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
