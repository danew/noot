import AppKit

// Light markdown: headings, *bold*, todo checkboxes, bare URLs and [text](url) links.
//
// The text is always plain markdown. Styling is attributes only. Lines touched by
// the selection (while the note is focused) show their raw markdown; every other
// line is "rendered": link/bold syntax is hidden and `- [ ]` draws as a checkbox.

extension NSAttributedString.Key {
    /// Characters whose glyphs are suppressed (zero width) on rendered lines.
    static let nootHidden = NSAttributedString.Key("nootHidden")
    /// Marks the `[ ]` / `[x]` of a rendered todo. Value: Bool (checked).
    static let nootCheckbox = NSAttributedString.Key("nootCheckbox")
}

enum Markdown {
    static let baseFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    static let boldFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold)
    static let headingFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .heavy)

    static var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: baseFont, .foregroundColor: NSColor.textColor]
    }

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let headingRe = re(#"^#{1,6}(\s|$)"#)
    private static let listPrefixRe = re(#"^\s*(?:[-*+]|\d+[.)]) (?:\[[ xX]\] )?"#)
    private static let todoRe = re(#"^(\s*[-*+] )\[([ xX])\](?=\s|$)"#)
    // Slack-style *bold*: single asterisks, not touching word characters or other asterisks.
    private static let boldRe = re(#"(?<![*\w])\*(?=[^\s*])(.+?)(?<=[^\s*])\*(?![*\w])"#)
    private static let mdLinkRe = re(#"\[([^\]\n]+)\]\(([^)\s]+)\)"#)
    private static let urlRe = re(#"\bhttps?://[^\s<>()\[\]]+"#)

    private static let listPartsRe = re(#"^(\s*)(?:([-*+])|(\d+)([.)])) (\[[ xX]\] )?"#)

    /// For a list line (without its newline): the length of its marker prefix, whether
    /// anything follows the prefix, and the prefix the next item should start with.
    /// `1.` continues as `2.`; a todo (checked or not) continues as an unchecked `[ ]`.
    static func listContinuation(of line: String) -> (prefixLength: Int, indent: String, isEmpty: Bool, next: String)? {
        let ns = line as NSString
        guard let m = listPartsRe.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func group(_ i: Int) -> String? {
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        var next = group(1) ?? ""
        if let bullet = group(2) {
            next += bullet
        } else if let n = group(3).flatMap({ Int($0) }), let sep = group(4) {
            next += "\(n + 1)\(sep)"
        }
        next += " "
        if group(5) != nil { next += "[ ] " }
        let rest = ns.substring(from: m.range.length)
        return (m.range.length, group(1) ?? "", rest.trimmingCharacters(in: .whitespaces).isEmpty, next)
    }

    /// Indent width in columns (a tab counts as 4).
    private static func indentWidth(_ line: String) -> Int {
        var w = 0
        for c in line {
            if c == " " { w += 1 } else if c == "\t" { w += 4 } else { break }
        }
        return w
    }

    /// The marker an empty, indented list item becomes when moved up one nesting level.
    /// `above` is the preceding lines, nearest first. The new level is the nearest line
    /// above with less indentation: a list item there is continued (so `1.` → `2.`);
    /// otherwise the item keeps its own marker at that indentation.
    /// Returns nil if `line` isn't an indented list item.
    static func outdentedMarker(of line: String, above: some Sequence<String>) -> String? {
        guard let item = listContinuation(of: line), !item.indent.isEmpty else { return nil }
        let width = indentWidth(item.indent)
        let ownMarker = String((line as NSString).substring(to: item.prefixLength).dropFirst(item.indent.count))
        for prev in above where !prev.trimmingCharacters(in: .whitespaces).isEmpty {
            guard indentWidth(prev) < width else { continue }
            if let parent = listContinuation(of: prev) { return parent.next }
            return String(prev.prefix { $0 == " " || $0 == "\t" }) + ownMarker
        }
        return ownMarker
    }

    /// Width of one character in the (monospaced) base font.
    static let charWidth = ("0" as NSString).size(withAttributes: [.font: baseFont]).width

    static func apply(to storage: NSTextStorage, activeRanges: [NSRange]) {
        let text = storage.string as NSString
        let full = NSRange(location: 0, length: text.length)

        storage.beginEditing()
        storage.setAttributes(baseAttributes, range: full)

        text.enumerateSubstrings(in: full, options: [.byParagraphs, .substringNotRequired]) { _, line, _, _ in
            let active = activeRanges.contains { $0.location <= NSMaxRange(line) && NSMaxRange($0) >= line.location }
            styleLine(line, in: text, storage: storage, active: active)
        }
        storage.endEditing()
    }

    private static func styleLine(_ line: NSRange, in text: NSString, storage: NSTextStorage, active: Bool) {
        let syntaxColor = NSColor.tertiaryLabelColor
        func hide(_ r: NSRange) {
            if active { storage.addAttribute(.foregroundColor, value: syntaxColor, range: r) }
            else { storage.addAttribute(.nootHidden, value: true, range: r) }
        }
        func link(_ r: NSRange, _ url: String) {
            storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r)
            // Clickable only when rendered; on the line being edited a click just edits.
            if !active, let u = URL(string: url) { storage.addAttribute(.link, value: u, range: r) }
        }

        // Heading: whole line heavy, keep the #s.
        let isHeading = headingRe.firstMatch(in: text as String, range: line) != nil
        if isHeading { storage.addAttribute(.font, value: headingFont, range: line) }

        // Lists: wrapped lines hang-indent to line up with the text after the bullet/checkbox.
        if let m = listPrefixRe.firstMatch(in: text as String, range: line) {
            let style = NSMutableParagraphStyle()
            style.headIndent = CGFloat(m.range.length) * charWidth
            storage.addAttribute(.paragraphStyle, value: style, range: line)
        }

        // Todo: `- [ ] ` → checkbox drawn over the `[ ]`; the `- ` is blanked so nothing shifts.
        if let m = todoRe.firstMatch(in: text as String, range: line) {
            let bullet = m.range(at: 1)
            let box = NSRange(location: NSMaxRange(bullet), length: 3)
            let checked = text.substring(with: m.range(at: 2)) != " "
            if checked {
                let start = min(NSMaxRange(box) + 1, NSMaxRange(line)) // skip the space after ]
                let rest = NSRange(location: start, length: NSMaxRange(line) - start)
                storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                       .foregroundColor: NSColor.secondaryLabelColor], range: rest)
            }
            if !active {
                storage.addAttribute(.foregroundColor, value: NSColor.clear, range: NSUnionRange(bullet, box))
                storage.addAttributes([.nootCheckbox: checked, .cursor: NSCursor.pointingHand], range: box)
            }
        }

        // *bold*
        for m in boldRe.matches(in: text as String, range: line) {
            if !isHeading { storage.addAttribute(.font, value: boldFont, range: m.range(at: 1)) }
            hide(NSRange(location: m.range.location, length: 1))
            hide(NSRange(location: NSMaxRange(m.range) - 1, length: 1))
        }

        // [text](url)
        var linkRanges: [NSRange] = []
        for m in mdLinkRe.matches(in: text as String, range: line) {
            linkRanges.append(m.range)
            let label = m.range(at: 1)
            link(label, text.substring(with: m.range(at: 2)))
            hide(NSRange(location: m.range.location, length: 1))                                  // [
            hide(NSRange(location: NSMaxRange(label), length: NSMaxRange(m.range) - NSMaxRange(label))) // ](url)
        }

        // Bare URLs (not already inside a [text](url)).
        for m in urlRe.matches(in: text as String, range: line) {
            if linkRanges.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) { continue }
            var r = m.range
            while r.length > 0, ".,;:!?'\"".contains(Character(text.substring(with: NSRange(location: NSMaxRange(r) - 1, length: 1)))) {
                r.length -= 1
            }
            link(r, text.substring(with: r))
        }
    }
}

/// Suppresses glyphs marked hidden and draws todo checkboxes.
final class NoteLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    override init() {
        super.init()
        delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }

    func layoutManager(_ lm: NSLayoutManager,
                       shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                       characterIndexes charIndexes: UnsafePointer<Int>,
                       font aFont: NSFont,
                       forGlyphRange glyphRange: NSRange) -> Int {
        guard let ts = textStorage else { return 0 }
        var newProps: [NSLayoutManager.GlyphProperty]?
        for i in 0..<glyphRange.length where ts.attribute(.nootHidden, at: charIndexes[i], effectiveRange: nil) != nil {
            if newProps == nil { newProps = Array(UnsafeBufferPointer(start: props, count: glyphRange.length)) }
            newProps![i] = .null
        }
        guard let newProps else { return 0 }
        setGlyphs(glyphs, properties: newProps, characterIndexes: charIndexes, font: aFont, forGlyphRange: glyphRange)
        return glyphRange.length
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard let ts = textStorage, let tc = textContainers.first else { return }
        let chars = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        ts.enumerateAttribute(.nootCheckbox, in: chars) { value, range, _ in
            guard let checked = value as? Bool else { return }
            let rect = boundingRect(forGlyphRange: glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: tc)
            Self.drawCheckbox(centeredIn: rect.offsetBy(dx: origin.x, dy: origin.y), checked: checked)
        }
    }

    static func drawCheckbox(centeredIn rect: NSRect, checked: Bool) {
        let s = (fontSize * 0.9).rounded()
        let box = NSRect(x: (rect.midX - s / 2).rounded(), y: (rect.midY - s / 2).rounded(), width: s, height: s)
        let path = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        if checked {
            NSColor.controlAccentColor.setFill()
            path.fill()
            let check = NSBezierPath()
            check.move(to: NSPoint(x: box.minX + s * 0.24, y: box.minY + s * 0.52))
            check.line(to: NSPoint(x: box.minX + s * 0.43, y: box.minY + s * 0.71))
            check.line(to: NSPoint(x: box.minX + s * 0.77, y: box.minY + s * 0.31))
            check.lineWidth = 1.6
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            NSColor.white.setStroke()
            check.stroke()
        } else {
            path.lineWidth = 1
            NSColor.secondaryLabelColor.setStroke()
            path.stroke()
        }
    }
}

final class NoteTextView: NSTextView {
    private var restyling = false

    /// Re-applies markdown styling. Lines under the selection stay raw while focused.
    func restyle() {
        guard !restyling, let ts = textStorage, let lm = layoutManager else { return }
        // Can't mutate attributes while the storage is mid-edit; try again next turn.
        guard ts.editedMask.isEmpty else {
            DispatchQueue.main.async { [weak self] in self?.restyle() }
            return
        }
        restyling = true
        defer { restyling = false }
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        let active = focused ? selectedRanges.map(\.rangeValue) : []
        Markdown.apply(to: ts, activeRanges: active)
        let full = NSRange(location: 0, length: ts.length)
        lm.invalidateGlyphs(forCharacterRange: full, changeInLength: 0, actualCharacterRange: nil)
        lm.invalidateLayout(forCharacterRange: full, actualCharacterRange: nil)
        typingAttributes = Markdown.baseAttributes
        needsDisplay = true
    }

    override func didChangeText() {
        super.didChangeText()
        restyle()
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        // Wait until a drag-select finishes so text doesn't shift under the mouse.
        if !stillSelecting { restyle() }
    }

    // Return on a list line starts the next item. Return on an empty item moves it up one
    // nesting level, or ends the list if it's already at the top level.
    // Pressing it with the caret inside the marker itself is a plain newline.
    override func insertNewline(_ sender: Any?) {
        let text = string as NSString
        let sel = selectedRange()
        let para = text.paragraphRange(for: NSRange(location: sel.location, length: 0))
        var lineEnd = NSMaxRange(para)
        while lineEnd > para.location, "\n\r\u{2028}\u{2029}".contains(Character(text.substring(with: NSRange(location: lineEnd - 1, length: 1)))) {
            lineEnd -= 1
        }
        let line = text.substring(with: NSRange(location: para.location, length: lineEnd - para.location))
        guard let list = Markdown.listContinuation(of: line),
              sel.location >= para.location + list.prefixLength else {
            return super.insertNewline(sender)
        }
        if list.isEmpty && sel.length == 0 {
            // Nested: outdent the marker. Top level: clear it instead of adding another.
            let replacement = Markdown.outdentedMarker(of: line, above: linesAbove(para.location)) ?? ""
            let r = NSRange(location: para.location, length: lineEnd - para.location)
            if shouldChangeText(in: r, replacementString: replacement) {
                textStorage?.replaceCharacters(in: r, with: replacement)
                didChangeText()
                setSelectedRange(NSRange(location: para.location + (replacement as NSString).length, length: 0))
            }
            return
        }
        insertText("\n" + list.next, replacementRange: sel)
    }

    /// Lines before `location`, nearest first.
    private func linesAbove(_ location: Int) -> [String] {
        (string as NSString).substring(to: location).components(separatedBy: .newlines).reversed()
    }

    override func becomeFirstResponder() -> Bool { defer { restyle() }; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { defer { restyle() }; return super.resignFirstResponder() }

    // Clicking a rendered checkbox toggles it without moving the caret.
    override func mouseDown(with e: NSEvent) {
        if let box = checkbox(at: convert(e.locationInWindow, from: nil)) {
            let inner = NSRange(location: box.location + 1, length: 1)
            let next = (string as NSString).substring(with: inner) == " " ? "x" : " "
            if shouldChangeText(in: inner, replacementString: next) {
                textStorage?.replaceCharacters(in: inner, with: next)
                didChangeText()
            }
            return
        }
        super.mouseDown(with: e)
    }

    private func checkbox(at point: NSPoint) -> NSRange? {
        guard let lm = layoutManager, let tc = textContainer, let ts = textStorage, ts.length > 0 else { return nil }
        let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let ci = lm.characterIndexForGlyph(at: lm.glyphIndex(for: p, in: tc))
        guard ci < ts.length else { return nil }
        var range = NSRange()
        guard ts.attribute(.nootCheckbox, at: ci, effectiveRange: &range) != nil else { return nil }
        let rect = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: tc)
        return rect.contains(p) ? range : nil
    }
}
