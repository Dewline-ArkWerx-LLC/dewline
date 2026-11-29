import AppKit

/// A list item's layout: its marker in the room left of its text, its lines at its depth's text x, and a hidden bullet
/// drawn as a disc, ring or square.
@MainActor
enum ListLayout {
    /// Lays out each item of `block`, which starts at `offset` in `styled`. An item d items deep has its text and
    /// later lines at text x, `quoteIndent` + d list steps, and its indentation at zero advance and no caret stop, so 2
    /// spaces, 4 spaces and a tab give the same x. A bullet's center sits 0.75 em left of the text, a number's delimiter
    /// ends 0.375 em left of it, a task's run ends at it, and a marker line under an item takes L/6 above it. `text`
    /// is the storage's, for the line above the block; `widths` holds the runs measured so far; `selection` is in the
    /// coordinates of `styled`.
    static func style(
        _ block: BlockMap.Block, offset: Int, in styled: NSMutableAttributedString, text: NSString, widths: inout [NSAttributedString: CGFloat],
        quoteIndent: CGFloat, selection: [NSRange]
    ) {
        let items = block.spans.filter { $0.kind == .item }.map { $0.shifted(by: offset) }
        guard !items.isEmpty else { return }
        let store = ThemeStore.shared
        let string = styled.mutableString
        let em = CGFloat(store.bodySize)
        let step = store.listStep
        let boxes = block.spans.compactMap { span -> Int? in
            if case .taskBox = span.kind { span.range.location + offset } else { nil }
        }
        let quoted = [.quote, .callout].contains(block.kind)
        // Each quote line's `>` and its blank. A plain quote's reveal sets a line's first indent to its head indent less
        // its `.dewlineListRoom` and the width of its shown markers (`MarkdownStyler.hang`), so its lines keep to that rule.
        let quotes = quoted ? block.spans.filter { $0.kind == .quote }.map { NSRange(location: $0.range.location + offset, length: $0.content.location - $0.range.location) } : []
        let hangs = block.kind == .quote
        // Code, tables and pictures lay out their own lines.
        let literals = block.spans.filter { [.fencedCode, .tableHead, .tableRow, .displayMath].contains($0.kind) }.map { $0.shifted(by: offset).range }
            + block.rendered.map { NSRange(location: $0.range.location + offset, length: $0.range.length) }
        func measure(_ range: NSRange) -> CGFloat {
            let text = styled.attributedSubstring(from: range)
            let width = widths[text] ?? text.size().width
            widths[text] = width
            return width
        }
        /// Hides the blanks at the start of `line` before `end`, past its quote markers, as no caret stop, and returns
        /// whether there were any and whether a tab was among them.
        func hide(_ line: NSRange, before end: Int) -> (any: Bool, tab: Bool) {
            var (at, hidden) = (line.location, (any: false, tab: false))
            while at < end {
                if let marker = quotes.first(where: { $0.location == at && $0.length > 0 }) {
                    at = NSMaxRange(marker)
                    continue
                }
                guard [0x20, 0x09].contains(string.character(at: at)) else { break }
                styled.addAttributes([.font: MarkdownStyler.hiddenFont, .foregroundColor: NSColor.clear, .dewlineSkip: true], range: NSRange(location: at, length: 1))
                hidden = (true, hidden.tab || string.character(at: at) == 0x09)
                at += 1
            }
            return hidden
        }
        /// The width a plain quote's reveal takes off `line`'s first indent: its last quote marker's, while it shows.
        func shown(_ line: NSRange) -> CGFloat {
            guard hangs, let marker = quotes.last(where: { NSLocationInRange($0.location, line) }),
                (styled.attribute(.font, at: marker.location, effectiveRange: nil) as? NSFont)?.pointSize ?? 0 > 1
            else { return 0 }
            return measure(marker)
        }
        func indent(_ line: NSRange, first: CGFloat, head: CGFloat, before: CGFloat?, tabbed: Bool) {
            let style = (styled.attribute(.paragraphStyle, at: line.location, effectiveRange: nil) as? NSParagraphStyle ?? .default).mutableCopy() as! NSMutableParagraphStyle
            (style.firstLineHeadIndent, style.headIndent) = (first, head)
            if let before { style.paragraphSpacingBefore = before }
            // A hidden tab still advances to the next tab stop; with none set and a 0.01 pt interval, it advances 0.01.
            if tabbed { (style.tabStops, style.defaultTabInterval) = ([], 0.01) }
            styled.addAttribute(.paragraphStyle, value: style, range: line)
        }
        for (index, item) in items.enumerated() {
            let enclosing = items[..<index].filter { NSLocationInRange(item.range.location, $0.range) }
            let depth = enclosing.count + 1
            let textX = quoteIndent + CGFloat(depth) * step
            let level = textX - step
            let line = string.paragraphRange(for: NSRange(location: item.range.location, length: 0))
            var end = NSMaxRange(line)
            while end > line.location, [0x0A, 0x0D].contains(string.character(at: end - 1)) { end -= 1 }
            let hidden = hide(line, before: item.range.location)
            var markerEnd = item.range.location
            while markerEnd < min(item.content.location, end), ![0x20, 0x09].contains(string.character(at: markerEnd)) { markerEnd += 1 }
            let marker = NSRange(location: item.range.location, length: markerEnd - item.range.location)
            // The run that ends where the text starts: the marker and its blanks, and a task's box and the blanks after it.
            var run = NSRange(location: item.range.location, length: min(item.content.location, end) - item.range.location)
            let task = boxes.contains(item.content.location) && item.content.location + 3 <= end
            if task {
                run.length += 3
                while NSMaxRange(run) < end, [0x20, 0x09].contains(string.character(at: NSMaxRange(run))) { run.length += 1 }
            }
            /// `range`'s advance on the line, with its last character's pair kerning with the one after it.
            func advance(_ range: NSRange) -> CGFloat {
                guard NSMaxRange(range) < end else { return measure(range) }
                let next = NSRange(location: NSMaxRange(range), length: 1)
                return measure(NSUnionRange(range, next)) - measure(next)
            }
            // Where the marker starts and the text after it.
            var start: CGFloat
            var textStart = textX
            // A task's run keeps its natural width, so its dash can start left of its level. Shown, it can start left of
            // the column, where it hangs as a heading's markers do; hidden under its box, it starts no further left.
            var hang: CGFloat = 0
            if task {
                start = textX - advance(run)
                let shows = selection.contains { $0.location <= item.content.location + 3 && NSMaxRange($0) >= item.range.location }
                hang = shows ? max(-start, 0) : 0
                start = max(start, -hang)
            } else if isBullet(at: item.range.location, in: string) {
                start = textX - (0.75 * em).rounded() - advance(marker) / 2
                styled.addAttribute(.dewlineListMarker, value: depth, range: marker)
            } else {
                if let font = styled.attribute(.font, at: item.range.location, effectiveRange: nil) as? NSFont {
                    styled.addAttributes([.font: store.tabular(font), .foregroundColor: store.color(.ink2)], range: marker)
                }
                let width = advance(marker)
                let gap = (0.375 * em).rounded()
                start = max(level, textX - gap - width)
                textStart = start + width + gap
            }
            // The run's blanks take the kern that starts the text at textStart. A kern takes a character's advance down to
            // zero and no further, so a run wider than its room gives up its blanks' room, the last blank's first.
            var kern = textStart - start - advance(run)
            let box = task ? NSRange(location: item.content.location, length: 3) : NSRange(location: NSNotFound, length: 0)
            for at in stride(from: NSMaxRange(run) - 1, through: markerEnd, by: -1) where kern != 0 && !NSLocationInRange(at, box) {
                guard [0x20, 0x09].contains(string.character(at: at)) else { continue }
                let part = kern > 0 ? kern : max(kern, -advance(NSRange(location: at, length: 1)))
                styled.addAttribute(.kern, value: part, range: NSRange(location: at, length: 1))
                kern -= part
            }
            // An indented item's marker is no caret stop either, so a click left of its text lands in it; an empty one's
            // keeps its stops, so the caret can stand where its text will start.
            if hidden.any, task || item.content.location < end {
                styled.addAttribute(.dewlineSkip, value: true, range: NSRange(location: item.range.location, length: (task ? item.content.location : NSMaxRange(run)) - item.range.location))
            }
            let above = line.location + block.range.location - offset
            let blankAbove = above > 0 && isBlank(text.paragraphRange(for: NSRange(location: above - 1, length: 0)), in: text, quoted: quoted)
            // A top-level list's first item takes the gap the block before it asks, which the styler sets on a block's
            // first line; in a quote, the first item after its text takes none.
            let first = enclosing.isEmpty && !items[..<index].contains { $0.range.location < item.range.location } && line.location != offset
            let before: CGFloat? = above == 0 || blankAbove || first ? nil : store.bodyLineHeight / 6
            if hangs {
                styled.addAttribute(.dewlineListRoom, value: textX - start, range: NSRange(location: line.location, length: 1))
                indent(line, first: max(start - shown(line), 0), head: textX, before: before, tabbed: hidden.tab)
            } else {
                indent(line, first: start + hang, head: textX + hang, before: before, tabbed: hidden.tab)
                if hang > 0 { styled.addAttribute(.dewlineHang, value: hang, range: line) }
            }
            // Wrapped lines, lazy and indented continuation lines and the item's later paragraphs, at its text.
            var at = NSMaxRange(line)
            while at < NSMaxRange(item.range) {
                let next = string.paragraphRange(for: NSRange(location: at, length: 0))
                at = NSMaxRange(next)
                guard !isBlank(next, in: string, quoted: quoted), !items.contains(where: { NSLocationInRange($0.range.location, next) }),
                    !literals.contains(where: { NSIntersectionRange($0, next).length > 0 })
                else { continue }
                indent(next, first: hangs ? max(textX - shown(next), 0) : textX, head: textX, before: nil, tabbed: hide(next, before: NSMaxRange(next)).tab)
            }
        }
    }

    /// Whether the item marker at `index` is a `-`, `*` or `+`.
    static func isBullet(at index: Int, in text: NSString) -> Bool {
        [0x2D, 0x2A, 0x2B].contains(text.character(at: index))
    }

    /// Whether `line` holds only blanks, its line break and, when `quoted`, quote markers.
    private static func isBlank(_ line: NSRange, in text: NSString, quoted: Bool) -> Bool {
        (line.location..<NSMaxRange(line)).allSatisfy { [0x20, 0x09, 0x0A, 0x0D].contains(text.character(at: $0)) || (quoted && text.character(at: $0) == 0x3E) }
    }
}

/// A list item's paragraph whose `-`, `*` or `+` marker is hidden: a shape in `ink2` centered on the marker, on the
/// middle of the x-height, by the item's depth: a disc, then a ring, then a square.
final class BulletFragment: NSTextLayoutFragment {
    /// The marker's offset in the paragraph.
    private let bullet: Int

    init(bullet: Int, textElement: NSTextElement) {
        self.bullet = bullet
        super.init(textElement: textElement, range: textElement.elementRange)
    }

    required init?(coder: NSCoder) {
        fatalError("BulletFragment is built in code")
    }

    /// The hidden bullet in `paragraph`, past its indent and any quote markers, that keeps its room and is followed by
    /// a space: the styler hides an item's marker that way and no other text.
    static func bullet(in paragraph: NSAttributedString) -> Int? {
        let text = paragraph.string as NSString
        var at = 0
        while at < text.length, [0x20, 0x09, 0x3E].contains(text.character(at: at)) { at += 1 }
        guard at + 1 < text.length, [0x2D, 0x2A, 0x2B].contains(text.character(at: at)), [0x20, 0x09].contains(text.character(at: at + 1)),
            paragraph.attribute(.foregroundColor, at: at, effectiveRange: nil) as? NSColor == NSColor.clear,
            (paragraph.attribute(.font, at: at, effectiveRange: nil) as? NSFont)?.pointSize ?? 0 > 1
        else { return nil }
        return at
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        super.draw(at: point, in: context)
        guard let line = textLineFragments.first(where: { NSLocationInRange(bullet, $0.characterRange) }),
            let font = line.attributedString.attribute(.font, at: bullet, effectiveRange: nil) as? NSFont
        else { return }
        let depth = line.attributedString.attribute(.dewlineListMarker, at: bullet, effectiveRange: nil) as? Int ?? 1
        let bounds = line.typographicBounds
        let center = CGPoint(
            x: point.x + bounds.minX + (line.locationForCharacter(at: bullet).x + line.locationForCharacter(at: bullet + 1).x) / 2,
            y: point.y + bounds.minY + line.glyphOrigin.y - font.xHeight / 2
        )
        func square(_ side: CGFloat) -> CGRect {
            CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        }
        let em = font.pointSize
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        MainActor.assumeIsolated { ThemeStore.shared.color(.ink2) }.set()
        switch depth {
        case 1:
            NSBezierPath(ovalIn: square(0.3 * em)).fill()
        case 2:
            let stroke = 0.0625 * em
            let ring = NSBezierPath(ovalIn: square(0.3 * em - stroke))
            ring.lineWidth = stroke
            ring.stroke()
        default:
            NSBezierPath(rect: square(0.24 * em)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

extension NSAttributedString.Key {
    /// A list item's marker, by the item's depth.
    static let dewlineListMarker = NSAttributedString.Key("DewlineListMarker")
    /// An item's line in a plain quote: how far left of its head indent its marker starts.
    static let dewlineListRoom = NSAttributedString.Key("DewlineListRoom")
}
