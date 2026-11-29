import AppKit

/// How one line of a rendered block lays out and draws: the value of `.dewlineBlock`. The picture's line reserves
/// its height, the block's other lines collapse, a failed block's last line carries the error below it, and folded
/// front matter's first line draws its summary. A laid-out table row draws its column rules, and a task item its box.
final class BlockLine: NSObject {
    enum Role {
        case picture(BlockPicture, label: String), collapsed, error(String), table(TableRule), task(TaskMark), summary(NSAttributedString)
    }

    let role: Role
    static let errorHeight: CGFloat = 20

    init(_ role: Role) {
        self.role = role
    }

    override func isEqual(_ object: Any?) -> Bool {
        switch (role, (object as? BlockLine)?.role) {
        case let (.picture(picture, label), .picture(other, otherLabel)?):
            picture.identity == other.identity && picture.size == other.size && label == otherLabel
        case (.collapsed, .collapsed?): true
        case let (.error(message), .error(other)?): message == other
        case let (.table(rule), .table(other)?): rule == other
        case let (.task(task), .task(other)?): task == other
        case let (.summary(line), .summary(other)?): line.isEqual(to: other)
        default: false
        }
    }

    override var hash: Int {
        switch role {
        case .picture(let picture, _): picture.identity.hashValue
        case .collapsed: 0
        case .error(let message): message.hashValue
        case .table(let rule): [rule.width, rule.hang].hashValue ^ rule.kind.hashValue
        case .task(let task): task.at
        case .summary(let line): line.string.hashValue
        }
    }
}

/// A table line's rules, in points from its first column's start: the delimiter line's runs across the columns under the
/// head (`across`) unless the caret shows its source, a body row's hairline sits in the space above it, and the last
/// body row (`closes`) draws one like the head's under it. A line whose source starts with a pipe hangs that pipe
/// `hang` left of the column. A table that takes the bleed starts `shift` left of the text edge. A row too wide for the
/// text draws its cells, wrapped in their columns, but the caret's: its text is `live`, laid out in its column, and the
/// row draws its pipes.
struct TableRule: Equatable {
    enum Kind {
        case head, delimiter, body
    }

    let width: CGFloat
    let across: Bool
    /// The delimiter line's rule, or a body row's hairline, which draws at 60%.
    let color: NSColor
    var kind = Kind.body
    var hang: CGFloat = 0
    var shift: CGFloat = 0
    var cells: [TableCell] = []
    var pipes: [TableCell] = []
    /// The caret's cell's text, from the paragraph's start.
    var live: NSRange?
    var closes = false
}

/// A cell drawn at `x`, `top` below its row's first line top, wrapped to `width`, all in points from its row's first
/// column. `source` is the cell's text in the row's paragraph, from the paragraph's start.
struct TableCell: Equatable {
    let x: CGFloat
    let top: CGFloat
    let width: CGFloat
    let text: NSAttributedString
    let source: NSRange

    /// The grounds the cell's code spans draw on, from the cell's top left, as a body chip's: on each line `text` sets at
    /// `width`, a span's part on it takes a rounded rect from `chipPad` before its first glyph that shows to `chipPad`
    /// past its last, the blanks and zero-width characters that end the line left out, from 1 pt over the code's
    /// ascender to 1 pt under its descender.
    var chips: [CGPath] {
        var code = false
        text.enumerateAttribute(.dewlineCodeChip, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            if value != nil { (code, stop.pointee) = (true, true) }
        }
        guard code else { return [] }
        let pad = MainActor.assumeIsolated { MarkdownStyler.chipPad }
        let frame = CTFramesetterCreateFrame(
            CTFramesetterCreateWithAttributedString(text), CFRange(), CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 100_000), transform: nil), nil)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(), &origins)
        let string = text.string as NSString
        var (chips, top): ([CGPath], CGFloat) = ([], 0)
        for (line, origin) in zip(lines, origins) {
            let range = CTLineGetStringRange(line)
            let part = NSRange(location: range.location, length: range.length)
            // The line as NSStringDrawing sets it, whose baseline CoreText's frame places elsewhere.
            let box = text.attributedSubstring(from: part).boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude), options: [])
            // Where each character's glyph starts and ends on the line.
            var glyphs: [Int: (start: CGFloat, end: CGFloat)] = [:]
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let count = CTRunGetGlyphCount(run)
                var (positions, advances, indices) = ([CGPoint](repeating: .zero, count: count), [CGSize](repeating: .zero, count: count), [CFIndex](repeating: 0, count: count))
                CTRunGetPositions(run, CFRange(), &positions)
                CTRunGetAdvances(run, CFRange(), &advances)
                CTRunGetStringIndices(run, CFRange(), &indices)
                for glyph in 0..<count { glyphs[indices[glyph]] = (origin.x + positions[glyph].x, origin.x + positions[glyph].x + advances[glyph].width) }
            }
            text.enumerateAttribute(.dewlineCodeChip, in: part) { value, span, _ in
                // A hidden backtick shows nothing.
                let shown = (span.location..<NSMaxRange(span)).filter { glyphs[$0] != nil && (text.attribute(.font, at: $0, effectiveRange: nil) as? NSFont)?.pointSize ?? 0 >= 1 }
                guard value != nil, let first = shown.first, let last = shown.last(where: { ![0x20, 0x09, 0xA0, 0x200B, 0x2060].contains(string.character(at: $0)) }),
                    let start = glyphs[first]?.start, let end = glyphs[last]?.end, let font = text.attribute(.font, at: last, effectiveRange: nil) as? NSFont
                else { return }
                let ground = CGRect(x: start - pad, y: top + box.maxY - font.ascender - 1, width: end - start + 2 * pad, height: font.ascender - font.descender + 2)
                chips.append(CGPath(roundedRect: ground, cornerWidth: 3, cornerHeight: 3, transform: nil))
            }
            top += box.height
        }
        return chips
    }
}

/// A task item's box, where a sibling's bullet sits, for the `[ ]` that starts `at` characters into the line.
struct TaskMark: Equatable {
    let at: Int
    let checked: Bool
    let label: String
    /// The open box's edge.
    let stroke: NSColor
    /// The done box's fill, under a check in `mark`.
    let check: NSColor
    let mark: NSColor
}

extension NSAttributedString.Key {
    static let dewlineBlock = NSAttributedString.Key("DewlineBlock")
}

/// Paragraphs that carry `.dewlineBlock` lay out as `BlockFragment`s.
final class BlockFragments: NSObject, NSTextLayoutManagerDelegate {
    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        guard let paragraph = textElement as? NSTextParagraph, paragraph.attributedString.length > 0,
            let line = paragraph.attributedString.attribute(.dewlineBlock, at: 0, effectiveRange: nil) as? BlockLine
        else { return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange) }
        return BlockFragment(line, textElement: textElement)
    }
}

/// Draws a block's picture in place of its hidden first line, nothing for its collapsed lines, and the error
/// under a failed block's source. The heights come from the line's paragraph style.
final class BlockFragment: NSTextLayoutFragment {
    let line: BlockLine

    init(_ line: BlockLine, textElement: NSTextElement) {
        self.line = line
        super.init(textElement: textElement, range: textElement.elementRange)
    }

    required init?(coder: NSCoder) {
        fatalError("BlockFragment is built in code")
    }

    private var column: CGFloat {
        textLayoutManager?.textContainer?.column ?? 0
    }

    private var textBottom: CGFloat {
        textLineFragments.last?.typographicBounds.maxY ?? 0
    }

    /// The first line's top, below the space before the paragraph.
    var lineTop: CGFloat {
        textLineFragments.first?.typographicBounds.minY ?? 0
    }

    override var renderingSurfaceBounds: CGRect {
        switch line.role {
        case .picture(let picture, _): CGRect(origin: CGPoint(x: picture.x(in: column), y: lineTop), size: picture.size)
        case .collapsed: .zero
        case .table(let rule): tableSurface(rule)
        case .task: super.renderingSurfaceBounds
        case .summary(let line): CGRect(origin: .zero, size: CGSize(width: line.size().width + 16, height: layoutFragmentFrame.height))
        case .error:
            // The error is wider than the line it hangs under.
            super.renderingSurfaceBounds.union(CGRect(
                x: 0, y: textBottom, width: column, height: BlockLine.errorHeight
            ))
        }
    }

    /// A table line's text and pipes, and its rules, which run from the first column to a chip's pad past the last, the
    /// closing one a quarter line below the row, and its cells' chips, which reach a chip's pad left of their column.
    private func tableSurface(_ rule: TableRule) -> CGRect {
        let (pad, quarter) = MainActor.assumeIsolated { (MarkdownStyler.chipPad, ThemeStore.shared.bodyLineHeight / 4) }
        let left = min(textStart, tableStart - pad, 0)
        return super.renderingSurfaceBounds.union(CGRect(
            x: left, y: -1, width: tableStart + rule.width + pad + 1 - left, height: layoutFragmentFrame.height + (rule.closes ? quarter + 0.5 : 0) + 2
        )).union(rule.pipes.reduce(.null) { $0.union(frame(of: $1)) })
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        switch line.role {
        case .picture(let picture, _):
            let frame = CGRect(origin: CGPoint(x: point.x + picture.x(in: column), y: point.y + lineTop), size: picture.size)
            let dark = NSAppearance.currentDrawing().isDark
            guard case .image = picture.art, dark || picture.kind == .image else { return picture.draw(in: frame, of: context) }
            // An embedded image draws in 6 pt corners with a 1 px rim, black at 8% on a light page and white at 10% on a
            // dark one, where it also draws at 88% brightness; on a dark page a link card takes a faint 1 pt rim, so a
            // light one reads as placed.
            guard picture.kind == .image else {
                picture.draw(in: frame, of: context)
                context.setStrokeColor(CGColor(gray: 1, alpha: 0.08))
                context.setLineWidth(1)
                return context.stroke(frame.insetBy(dx: 0.5, dy: 0.5))
            }
            context.setStrokeColor(dark ? CGColor(gray: 1, alpha: 0.1) : CGColor(gray: 0, alpha: 0.08))
            let pixel = 1 / max(abs(context.convertToDeviceSpace(CGSize(width: 1, height: 1)).width), 1)
            let radius = min(6, frame.width / 2, frame.height / 2)
            context.saveGState()
            context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.clip()
            context.beginTransparencyLayer(in: frame, auxiliaryInfo: nil)
            picture.draw(in: frame, of: context)
            if dark {
                context.setBlendMode(.sourceAtop)
                context.setFillColor(CGColor(gray: 0, alpha: 0.12))
                context.fill(frame)
            }
            context.endTransparencyLayer()
            context.restoreGState()
            let rim = frame.insetBy(dx: pixel / 2, dy: pixel / 2)
            let inner = max(min(radius - pixel / 2, rim.width / 2, rim.height / 2), 0)
            context.addPath(CGPath(roundedRect: rim, cornerWidth: inner, cornerHeight: inner, transform: nil))
            context.setLineWidth(pixel)
            context.strokePath()
        case .collapsed:
            break
        case .summary(let line):
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            let height = textLineFragments.first?.typographicBounds.height ?? layoutFragmentFrame.height
            line.draw(at: CGPoint(x: point.x + (textLayoutManager?.textContainer?.lineFragmentPadding ?? 0), y: point.y + lineTop + (height - line.size().height) / 2))
            NSGraphicsContext.restoreGraphicsState()
        case .error(let message):
            super.draw(at: point, in: context)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            NSAttributedString(string: message, attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
            ]).draw(at: CGPoint(x: point.x, y: point.y + textBottom + 3))
            NSGraphicsContext.restoreGraphicsState()
        case .table(let rule):
            super.draw(at: point, in: context)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            // The rules run from the first column to a chip's pad past the last, over the ground of a code chip at a
            // cell's end.
            let (pad, quarter, head, ground) = MainActor.assumeIsolated {
                (MarkdownStyler.chipPad, ThemeStore.shared.bodyLineHeight / 4, ThemeStore.shared.color(.quoteRule), ThemeStore.shared.color(.codeBackground))
            }
            let (left, width) = (point.x + tableStart, rule.width + pad)
            let pixel = 1 / max(abs(context.convertToDeviceSpace(CGSize(width: 1, height: 1)).width), 1)
            if rule.across {
                rule.color.setFill()
                let middle = ((textLineFragments.first?.typographicBounds.height ?? layoutFragmentFrame.height) / 2).rounded()
                NSRect(x: left, y: point.y + lineTop + middle - 0.5, width: width, height: 1).fill()
            }
            // The head's rule a quarter line below the last row, on whole device pixels.
            if rule.closes {
                head.setFill()
                NSRect(x: left, y: ((point.y + layoutFragmentFrame.height + quarter - 0.5) / pixel).rounded() * pixel, width: width, height: 1).fill()
            }
            // One device pixel at the middle of the space above a body row.
            if rule.kind == .body, lineTop > 0 {
                rule.color.withAlphaComponent(0.6).setFill()
                NSRect(x: left, y: ((point.y + lineTop / 2) / pixel).rounded(.down) * pixel, width: width, height: pixel).fill()
            }
            // Each cell's chips, then the text over them.
            ground.setFill()
            for cell in rule.cells {
                let origin = frame(of: cell).origin
                context.saveGState()
                context.translateBy(x: point.x + origin.x, y: point.y + origin.y)
                for chip in cell.chips { NSBezierPath(cgPath: chip).fill() }
                context.restoreGState()
            }
            for cell in rule.cells + rule.pipes {
                cell.text.draw(with: frame(of: cell).offsetBy(dx: point.x, dy: point.y), options: .usesLineFragmentOrigin)
            }
            NSGraphicsContext.restoreGraphicsState()
        case .task(let task):
            super.draw(at: point, in: context)
            guard let box = taskBoxRect?.offsetBy(dx: point.x, dy: point.y) else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            let radius = box.width * 0.22
            if task.checked {
                task.check.setFill()
                NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius).fill()
                let mark = NSBezierPath()
                mark.move(to: NSPoint(x: box.minX + box.width * 0.25, y: box.minY + box.height * 0.52))
                mark.line(to: NSPoint(x: box.minX + box.width * 0.43, y: box.minY + box.height * 0.7))
                mark.line(to: NSPoint(x: box.minX + box.width * 0.76, y: box.minY + box.height * 0.3))
                mark.lineWidth = 1.75
                mark.lineCapStyle = .round
                mark.lineJoinStyle = .round
                task.mark.setStroke()
                mark.stroke()
            } else {
                let outline = NSBezierPath(roundedRect: box.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
                outline.lineWidth = 1.5
                task.stroke.setStroke()
                outline.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// A table line's leading pipe hangs left of its first column, and a table that takes the bleed starts left of the
    /// text edge.
    override var leadingPadding: CGFloat {
        guard case .table(let rule) = line.role else { return super.leadingPadding }
        return -rule.hang - rule.shift
    }

    /// Where the first line's text starts, in this fragment's coordinates.
    var textStart: CGFloat {
        guard let line = textLineFragments.first else { return 0 }
        return line.typographicBounds.minX + line.locationForCharacter(at: line.characterRange.location).x
    }

    /// Where a table line's first column starts, in this fragment's coordinates: past its hanging pipe, and at the
    /// table's start in a wrapped row laid out for the caret's cell, whose text starts in its column as the cell aligns.
    var tableStart: CGFloat {
        guard case .table(let rule) = line.role else { return textStart }
        guard rule.live == nil else { return (textLayoutManager?.textContainer?.lineFragmentPadding ?? 0) - rule.shift - layoutFragmentFrame.minX }
        return textStart + rule.hang
    }

    /// A drawn table cell's box, in this fragment's coordinates: from its text's top to the fragment's foot.
    func frame(of cell: TableCell) -> CGRect {
        let top = lineTop + cell.top
        return CGRect(x: tableStart + cell.x, y: top, width: cell.width, height: layoutFragmentFrame.height - top)
    }

    /// A task's box, in this fragment's coordinates: a 0.75 em square centered 0.75 em left of the item's text, where a
    /// sibling bullet sits, standing on the first line's baseline.
    var taskBoxRect: CGRect? {
        guard case .task = line.role, let text = textLineFragments.first,
            let style = text.attributedString.attribute(.paragraphStyle, at: text.characterRange.location, effectiveRange: nil) as? NSParagraphStyle
        else { return nil }
        let size = MainActor.assumeIsolated { ThemeStore.shared.bodyFont.pointSize }
        let side = (0.75 * size).rounded()
        let bounds = text.typographicBounds
        // The paragraph's first character starts at its first line's head indent.
        let x = textStart - style.firstLineHeadIndent + style.headIndent - (0.75 * size).rounded()
        return CGRect(x: x - side / 2, y: bounds.minY + text.glyphOrigin.y - side, width: side, height: side)
    }
}
