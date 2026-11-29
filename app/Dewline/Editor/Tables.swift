import AppKit

/// GFM tables laid out in place, every row on one geometry: each pipe and the blank on either side of it keep their
/// room, clear, and further padding and extra cells take none, so each cell starts at its column, its leading pipe hangs
/// left of the first column, and the caret's row only shows its pipes. The delimiter line is a half line holding the rule
/// under the head, and shows its dashes in their columns to a caret on it. Body rows stand half a line apart, a hairline
/// between them. A column left unaligned whose body cells are all numbers aligns right.
/// Columns are as wide as their widest cell. A table starts at the text edge and runs right to the container's edge; a
/// wider one wraps in that room, or when its least widths do not fit there, in the `bleed` left of the text edge as
/// well, from the pane margin to the container's edge. Wrapped, each column wants its widest body cell, or its head's
/// least width when that is wider, so a long head wraps in its column; a column that wants no more than an even share of
/// the room left keeps what it wants, and the rest share what is left in proportion to what they want, never below their
/// least widths (a cell of 12 characters or fewer, else its longest word or the longest part of a code span between its
/// blanks, and a head no narrower than sets it in 2, 3 or 4 lines). Each row, tallest first, then takes the width that
/// sets it a line shorter from the columns that keep less than they want, while that makes the body shorter, or the
/// head with the body no taller. Of the head's 2 to 4 lines, the table takes the column widths that make the body
/// shortest, then the head. Its rows draw their cells wrapped in their columns and hanging from the row top, a code span
/// breaking only at its blanks on a rounded chip per line, but the caret's row lays out the caret's cell as text in its
/// column. A code span that opens a cell keeps its ground in the cell. While the selection is in the table, its columns
/// only widen and its rows never switch between one line and wrapped.
@MainActor
final class Tables {
    enum Alignment {
        case left, center, right
    }

    private struct Table {
        let head: BlockMap.Block
        let rows: [BlockMap.Block]

        var range: NSRange {
            NSUnionRange(head.range, rows.last?.range ?? head.range)
        }
    }

    private let map: BlockMap
    /// The token ranges of the heads and rows showing their source.
    private var revealed: Set<NSRange> = []
    /// The table holding the selection, by its head's location, its column widths, whether its rows wrap, and the width
    /// they were fit in.
    private var active: (head: Int, widths: [CGFloat], wraps: Bool, available: CGFloat)?
    /// The text column's width, and the room a table may take from the margin left of it.
    var prose = CGFloat.greatestFiniteMagnitude
    var bleed: CGFloat = 0
    /// The lines a wrapped table's head may take.
    var heads = 2...4
    /// The delimiter line's font for a body font and line height.
    private var dashes: (body: NSFont, line: CGFloat, font: NSFont)?

    init(map: BlockMap) {
        self.map = map
    }

    /// Moves the revealed rows past an edit the map has taken.
    func textDidChange(edited: NSRange, delta: Int) {
        let oldEnd = NSMaxRange(edited) - delta
        revealed = Set(revealed.compactMap { range in
            if NSMaxRange(range) < edited.location { return range }
            return range.location > oldEnd ? NSRange(location: range.location + delta, length: range.length) : nil
        })
    }

    /// `range` and the whole tables at its ends: a row's columns depend on every row.
    func covering(_ range: NSRange) -> NSRange {
        [range.location, max(NSMaxRange(range) - 1, range.location)].reduce(range) { range, location in
            table(at: location).map { NSUnionRange(range, $0.range) } ?? range
        }
    }

    /// The tables whose rows the selection entered or left since they were last styled, and a wrapped one whose caret's
    /// cell changed.
    func revealChanges(_ selection: [NSRange]) -> [NSRange] {
        var now: Set<NSRange> = []
        for range in selection {
            for block in map.blocks(touching: range) {
                for line in Self.lines(block) where Self.touches(line, selection) {
                    now.insert(line)
                    guard let active, active.wraps, table(at: line.location)?.head.range.location == active.head else { continue }
                    let cells = block.spans.filter { $0.kind == .tableCell }.map { $0.shifted(by: block.range.location).range }.filter { NSIntersectionRange($0, line) == $0 }
                    if let caret = Self.caretCell(cells, selection) { now.insert(cells[caret]) }
                }
            }
        }
        return Array(Set(now.symmetricDifference(revealed).compactMap { table(at: $0.location)?.range }))
    }

    /// Every table's lines, from its head to its last row.
    var ranges: [NSRange] {
        var ranges: [NSRange] = []
        map.walk(from: 0) { block in
            if block.kind == .tableHead, let range = range(at: block.range.location) { ranges.append(range) }
            return true
        }
        return ranges
    }

    /// Lays out the tables in `styled`, a copy of the storage from `offset` on, for a selection in its coordinates.
    func style(_ styled: NSMutableAttributedString, at offset: Int, selection: [NSRange], width: CGFloat) {
        let whole = NSRange(location: offset, length: styled.length)
        revealed = revealed.filter { !NSLocationInRange($0.location, whole) }
        for head in map.blocks(in: whole) where head.kind == .tableHead {
            let table = Table(head: head, rows: rows(after: head))
            guard NSMaxRange(table.range) <= NSMaxRange(whole) else { continue }
            lay(table, in: styled, at: offset, selection: selection, width: width)
        }
    }

    private func lay(_ table: Table, in styled: NSMutableAttributedString, at offset: Int, selection: [NSRange], width: CGFloat) {
        guard let headToken = table.head.spans.first(where: { $0.kind == .tableHead })?.shifted(by: table.head.range.location - offset) else { return }
        let store = ThemeStore.shared
        let text = styled.mutableString
        let header = headToken.content
        var delimiter = NSRange(location: NSMaxRange(header), length: NSMaxRange(headToken.range) - NSMaxRange(header))
        while delimiter.length > 0, [0x0A, 0x0D].contains(text.character(at: delimiter.location)) {
            delimiter = NSRange(location: delimiter.location + 1, length: delimiter.length - 1)
        }
        let alignments = Self.alignments(text.substring(with: delimiter))
        func spans(_ kind: SyntaxSpan.Kind, of block: BlockMap.Block) -> [SyntaxSpan] {
            block.spans.filter { $0.kind == kind }.map { $0.shifted(by: block.range.location - offset) }
        }
        // A caret in a cell's padding, where only typing puts it, keeps the blanks before it as the cell's text, so a
        // typed blank stays a caret stop.
        func cells(of block: BlockMap.Block) -> [(range: NSRange, content: NSRange)] {
            spans(.tableCell, of: block).map { cell in
                guard let caret = selection.first(where: { $0.length == 0 && NSMaxRange(cell.content) < $0.location && $0.location <= NSMaxRange(cell.range) })
                else { return (cell.range, cell.content) }
                return (cell.range, NSRange(location: cell.content.location, length: caret.location - cell.content.location))
            }
        }
        var lines = [(range: header, token: header, cells: cells(of: table.head), code: spans(.inlineCode, of: table.head))]
        for row in table.rows {
            guard let token = row.spans.first(where: { $0.kind == .tableRow })?.shifted(by: row.range.location - offset) else { continue }
            lines.append((token.range, token.range, cells(of: row), spans(.inlineCode, of: row)))
        }
        let count = lines[0].cells.count
        guard count > 0 else { return }

        // Every cell sets its figures tabular when its face has them; the head is semibold, H4's weight, in the
        // heading color.
        let body = MarkdownStyler.bodyFont
        let ink = store.color(.ink)
        for (index, line) in lines.enumerated() {
            for cell in line.cells.prefix(count) {
                styled.enumerateAttribute(.font, in: cell.content) { value, run, _ in
                    guard let font = value as? NSFont, font.pointSize >= 1 else { return }
                    let weighted = index > 0 ? font : font == body ? store.heading(4).font : store.font(font, adding: .bold)
                    styled.addAttribute(.font, value: store.tabular(weighted), range: run)
                }
                guard index == 0 else { continue }
                styled.enumerateAttribute(.foregroundColor, in: cell.content) { value, run, _ in
                    if value as? NSColor === ink { styled.addAttribute(.foregroundColor, value: store.color(.heading), range: run) }
                }
            }
        }
        // A column whose body cells are all numbers aligns right unless its delimiter row sets an alignment.
        var aligned = (0..<count).map { alignments.count > $0 ? alignments[$0] ?? .left : .left }
        for column in 0..<count where alignments.count <= column || alignments[column] == nil {
            let cells = lines.dropFirst().compactMap { $0.cells.count > column ? $0.cells[column].content : nil }
            if !cells.isEmpty, cells.allSatisfy({ Self.isNumber(text.substring(with: $0)) }) { aligned[column] = .right }
        }
        // A code span that opens a cell keeps its ground in the cell: its hidden opening backtick takes the chip's pad, so
        // its glyphs sit that far in from the cell's start.
        for line in lines {
            for cell in line.cells.prefix(count) {
                guard let opening = line.code.first(where: { $0.range.location == cell.content.location })?.markers.first,
                    (styled.attribute(.font, at: opening.location, effectiveRange: nil) as? NSFont)?.pointSize ?? 1 < 1
                else { continue }
                styled.addAttribute(.kern, value: MarkdownStyler.chipPad, range: NSRange(location: opening.location, length: 1))
            }
        }
        let measured = lines.map { line in line.cells.prefix(count).map { styled.attributedSubstring(from: $0.content).size().width } }
        let natural = (0..<count).map { column in (measured.map { $0.count > column ? $0[column] : 0 }.max() ?? 0).rounded(.up) }
        let gap = (body.pointSize * 1.5).rounded()
        let gaps = gap * CGFloat(count - 1)
        // While the selection is in the table its fit holds: one-line columns only widen, wrapped ones keep their widths
        // and the room they were fit in.
        let range = NSRange(location: table.head.range.location - offset, length: max(NSMaxRange(headToken.range), NSMaxRange(lines.last!.token)) - (table.head.range.location - offset))
        let inside = Self.touches(range, selection)
        var widths = natural
        // The room right of the text edge, or with the bleed left of it too.
        var available = width
        let wraps: Bool
        if inside, let held = active, held.head == table.head.range.location, held.widths.count == count, [width, width + bleed].contains(held.available) {
            wraps = held.wraps
            available = held.available
            widths = wraps ? held.widths : zip(natural, held.widths).map { max($0, $1) }
        } else {
            wraps = width + bleed > 0 && natural.reduce(0, +) + gaps > width
            if wraps {
                let drawn = lines.map { line in
                    line.cells.prefix(count).enumerated().map { Self.cell(styled.attributedSubstring(from: $1.content), aligned[$0]) }
                }
                let measures = Measures(drawn, count: count, line: store.bodyLineHeight)
                let narrowest = lines.map { line in
                    line.cells.prefix(count).map { cell in
                        let code = line.code.filter { NSIntersectionRange($0.range, cell.content) == $0.range }
                        return Self.least(styled.attributedSubstring(from: cell.content), code: code.map { NSRange(location: $0.range.location - cell.content.location, length: $0.range.length) })
                    }
                }
                // For each count of lines the head may take, its least widths and each column's.
                let caps = heads.map { cap in
                    let head = (0..<count).map { max(narrowest[0][$0], measures.width(0, $0, lines: cap)) }
                    return (head: head, least: (0..<count).map { column in narrowest.dropFirst().map { $0.count > column ? $0[column] : 0 }.reduce(head[column], max) })
                }
                // A table whose least widths do not fit right of the text edge takes the bleed as well.
                if caps.last!.least.reduce(0, +) + gaps > width { available = width + bleed }
                let room = available - gaps
                // The head takes the lines whose fit makes the body shortest, then the head, the fewer on a tie.
                var shortest: (widths: [CGFloat], rank: Rank)?
                for (index, cap) in caps.enumerated() where index == caps.count - 1 || cap.least.reduce(0, +) <= room {
                    let least = cap.least.reduce(0, +) > room ? cap.least.map { min($0, room / CGFloat(count)) } : cap.least
                    // A column wants its widest body cell, and its head's least width when that is wider: the head wraps
                    // in its column.
                    let wanted = (0..<count).map { column in
                        max((measured.dropFirst().map { $0.count > column ? $0[column] : 0 }.max() ?? 0).rounded(.up), cap.head[column])
                    }
                    let start = Self.fit(wanted, least: least, into: room)
                    // A column the fit gives all it wants keeps it.
                    let fitted = Self.balance(start, cells: measures, least: (0..<count).map { start[$0] >= wanted[$0] ? start[$0] : least[$0] })
                    let rank = measures.rank(fitted)
                    if shortest.map({ Self.shorter(rank, than: $0.rank) }) ?? true { shortest = (fitted, rank) }
                }
                widths = shortest!.widths
                // A table in the bleed runs to the container's edge, its columns sharing what the fit leaves by their
                // widths.
                let sum = widths.reduce(0, +)
                if available > width, sum > 0, sum < room {
                    widths = widths.map { ($0 * room / sum).rounded(.down) }
                    widths[count - 1] += room - widths.reduce(0, +)
                }
            }
        }
        if inside {
            active = (table.head.range.location, widths, wraps, available)
        } else if active?.head == table.head.range.location {
            active = nil
        }

        var starts: [CGFloat] = [0]
        for width in widths.dropLast() { starts.append(starts.last! + width + gap) }
        let total = starts.last! + widths.last!
        // A table fit in the bleed starts at the pane margin.
        let shift = available > width ? bleed : 0
        let lineHeight = store.bodyLineHeight
        let place = { (part: NSRange, cells: [(range: NSRange, content: NSRange)], measured: [CGFloat], aligned: [Alignment], font: NSFont, shown: Bool) in
            Self.place(part, cells: cells, measured: measured, aligned: aligned, starts: starts, widths: widths, gap: gap,
                pipe: NSAttributedString(string: "|", attributes: [.font: font]).size().width, blank: NSAttributedString(string: " ", attributes: [.font: font]).size().width,
                color: shown ? store.color(.syntax) : .clear, in: styled)
        }

        if delimiter.length > 0 {
            let paragraph = text.paragraphRange(for: delimiter)
            styled.addAttribute(.paragraphStyle, value: store.paragraphStyle(lineHeight: lineHeight / 2), range: paragraph)
            let source = Self.delimiterLine(header: header, token: headToken.range)
            let rule: TableRule
            if Self.touches(source, selection) {
                revealed.insert(NSRange(location: source.location + offset, length: source.length))
                // Its dash runs stand in for cells, at the largest half-point size whose ascender to descender fits
                // its half line.
                let font = dashFont(for: body, line: lineHeight / 2)
                styled.addAttributes([.font: font, .foregroundColor: store.color(.syntax)], range: delimiter)
                let runs = Self.cells(ofDelimiter: delimiter, in: text)
                let hang = place(delimiter, Array(runs.prefix(count)), runs.prefix(count).map { styled.attributedSubstring(from: $0.content).size().width },
                    Array(repeating: .left, count: count), font, true)
                rule = TableRule(width: total, across: false, color: store.color(.quoteRule), kind: .delimiter, hang: hang, shift: shift)
            } else {
                styled.addAttributes([.font: MarkdownStyler.hiddenFont, .foregroundColor: NSColor.clear], range: delimiter)
                var outside = IndexSet(integersIn: Range(delimiter)!)
                for run in Self.cells(ofDelimiter: delimiter, in: text) { outside.remove(integersIn: Range(run.content)!) }
                for part in outside.rangeView { styled.addAttribute(.dewlineSkip, value: true, range: NSRange(part)) }
                rule = TableRule(width: total, across: true, color: store.color(.quoteRule), kind: .delimiter, shift: shift)
            }
            styled.addAttribute(.dewlineBlock, value: BlockLine(.table(rule)), range: paragraph)
        }

        for (index, row) in lines.enumerated() {
            let shown = Self.touches(row.token, selection)
            if shown { revealed.insert(NSRange(location: row.token.location + offset, length: row.token.length)) }
            let paragraph = text.paragraphRange(for: NSRange(location: row.range.location, length: 0))
            // Body rows after the first stand half a line apart; the delimiter line spaces the first.
            let before = index > 1 ? lineHeight / 2 : 0
            let kind: TableRule.Kind = index == 0 ? .head : .body
            let color = store.color(index == 0 ? .quoteRule : .rule)
            // The last body row closes the table.
            let closes = index > 0 && index == lines.count - 1
            if wraps {
                var cells = row.cells.prefix(count).enumerated().map { column, cell in
                    let drawn = Self.cell(styled.attributedSubstring(from: cell.content), aligned[column])
                    return TableCell(x: starts[column], top: 0, width: widths[column], text: drawn,
                        source: NSRange(location: cell.content.location - paragraph.location, length: cell.content.length))
                }
                let heights = cells.map { $0.text.boundingRect(with: NSSize(width: $0.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height }
                let height = max(heights.max() ?? 0, lineHeight).rounded(.up)
                guard shown, let touched = Self.caretCell(row.cells.map(\.range), selection), !cells.isEmpty else {
                    // The hidden source draws no code chip; the drawn cells carry their own.
                    styled.addAttributes([.font: MarkdownStyler.hiddenFont, .foregroundColor: NSColor.clear], range: row.range)
                    styled.removeAttribute(.dewlineCodeChip, range: row.range)
                    styled.addAttribute(.paragraphStyle, value: store.paragraphStyle(lineHeight: height, before: before), range: paragraph)
                    styled.addAttribute(.dewlineBlock, value: BlockLine(.table(TableRule(width: total, across: false, color: color, kind: kind, shift: shift, cells: cells, closes: closes))), range: paragraph)
                    continue
                }
                // The caret's cell is text in its column, and the row's other cells stay drawn.
                revealed.insert(NSRange(location: row.cells[touched].range.location + offset, length: row.cells[touched].range.length))
                let live = min(touched, cells.count - 1)
                let content = row.cells[live].content
                Self.hide(row.range, but: content, cells: row.cells, in: styled)
                // The hidden text after the cell's takes a line of its own when blanks end the cell's last line.
                let after = NSRange(location: content.location, length: NSMaxRange(row.range) - content.location)
                let lines = Self.cell(styled.attributedSubstring(from: after), aligned[live])
                    .boundingRect(with: NSSize(width: widths[live], height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height
                let style = store.paragraphStyle(lineHeight: lineHeight, before: before).mutableCopy() as! NSMutableParagraphStyle
                (style.firstLineHeadIndent, style.headIndent, style.tailIndent) = (starts[live], starts[live], starts[live] + widths[live])
                style.paragraphSpacing = max(height - lines, 0)
                if aligned[live] != .left { style.alignment = aligned[live] == .center ? .center : .right }
                styled.addAttribute(.paragraphStyle, value: style, range: paragraph)
                // A pipe in syntax color centered in each gap on the row's first line, and past the columns where the
                // source has one.
                let pipe = NSAttributedString(string: "|", attributes: [.font: body, .foregroundColor: store.color(.syntax), .paragraphStyle: store.paragraphStyle(lineHeight: lineHeight)])
                let pipeWidth = pipe.size().width
                let pipes = (0...cells.count).compactMap { column -> TableCell? in
                    let at = column < cells.count ? row.cells[column].range.location - 1 : NSMaxRange(row.cells[column - 1].range)
                    guard NSLocationInRange(at, row.range), text.character(at: at) == 0x7C else { return nil }
                    let center = column < cells.count ? starts[column] - gap / 2 : starts[column - 1] + widths[column - 1] + gap / 2
                    return TableCell(x: center - pipeWidth / 2, top: 0, width: pipeWidth.rounded(.up), text: pipe, source: NSRange(location: at - paragraph.location, length: 1))
                }
                cells.remove(at: live)
                let rule = TableRule(
                    width: total, across: false, color: color, kind: kind, shift: shift, cells: cells, pipes: pipes,
                    live: NSRange(location: content.location - paragraph.location, length: content.length), closes: closes)
                styled.addAttribute(.dewlineBlock, value: BlockLine(.table(rule)), range: paragraph)
                continue
            }
            styled.addAttribute(.paragraphStyle, value: store.paragraphStyle(lineHeight: lineHeight, before: before), range: paragraph)
            let cells = Array(row.cells.prefix(count))
            let hang = place(row.range, cells, measured[index], aligned, body, shown)
            styled.addAttribute(.dewlineBlock, value: BlockLine(.table(TableRule(width: total, across: false, color: color, kind: kind, hang: hang, shift: shift, closes: closes))), range: paragraph)
        }
    }

    /// Lays out the line `part` on the columns at `starts`, `widths` wide and `gap` apart, for its cells' text
    /// `measured` wide, and returns how far its leading pipe hangs left of the first column. Each pipe and the blank on
    /// either side of it keep their room, `pipe` and `blank` wide, in `color`, centering the pipe on its gap; further
    /// blanks and cells past the columns take no room; none of them is a caret stop. No kern is negative, and none sits
    /// on the character before a cell's text or on its last glyph unless the source has no blank there: a caret beside
    /// a kerned character stands in the middle of the kern.
    private static func place(
        _ part: NSRange, cells: [(range: NSRange, content: NSRange)], measured: [CGFloat], aligned: [Alignment], starts: [CGFloat], widths: [CGFloat],
        gap: CGFloat, pipe pipeWidth: CGFloat, blank blankWidth: CGFloat, color: NSColor, in styled: NSMutableAttributedString
    ) -> CGFloat {
        let text = styled.mutableString
        var outside = IndexSet(integersIn: Range(part)!)
        for cell in cells { outside.remove(integersIn: Range(cell.content)!) }
        func pipe(_ at: Int) -> Int? {
            NSLocationInRange(at, part) && text.character(at: at) == 0x7C ? at : nil
        }
        func blank(_ at: Int) -> Int? {
            outside.contains(at) && text.character(at: at) == 0x20 ? at : nil
        }
        let leading = cells.first.flatMap { pipe($0.range.location - 1) }
        let trailing = cells.last.flatMap { pipe(NSMaxRange($0.range)) }
        // The blank after the pipe before each cell, and the one before the pipe after it.
        let left = cells.indices.map { $0 > 0 || leading != nil ? blank(cells[$0].range.location) : nil }
        let right = cells.indices.map { $0 < cells.count - 1 || trailing != nil ? blank(NSMaxRange(cells[$0].range) - 1) : nil }
        var kept = IndexSet((leading.map { [$0] } ?? []) + cells.dropFirst().map { $0.range.location - 1 } + (trailing.map { [$0] } ?? []))
        for at in (left + right).compactMap({ $0 }) { kept.insert(at) }
        // An empty cell's first blank is a caret stop, where its text will start.
        var skipped = outside
        for (column, cell) in cells.enumerated() where cell.content.length == 0 {
            if let blank = left[column] { skipped.remove(blank) }
        }
        for at in outside.rangeView {
            styled.addAttribute(.foregroundColor, value: color, range: NSRange(at))
        }
        for at in skipped.rangeView {
            styled.addAttribute(.dewlineSkip, value: true, range: NSRange(at))
        }
        for at in outside.subtracting(kept).rangeView {
            styled.addAttribute(.font, value: MarkdownStyler.hiddenFont, range: NSRange(at))
        }
        let hang = leading == nil ? 0 : gap / 2 + pipeWidth / 2
        // The pen runs from the line's start, `hang` left of the first column; each kern moves it from where the text
        // before it ends to where the next pipe or text wants it.
        var kerns: [Int: CGFloat] = [:]
        var pen: CGFloat = 0
        var last: Int?
        func advance(_ at: Int, _ width: CGFloat) {
            // An empty cell's one blank stands after the pipe before it and before the pipe after it.
            guard at != last else { return }
            pen += width
            last = at
        }
        func move(to x: CGFloat) {
            guard let last, x > pen else { return }
            kerns[last, default: 0] += x - pen
            pen = x
        }
        func cross(_ at: Int, after column: Int, center: CGFloat) {
            if column >= 0, let blank = right[column] { advance(blank, blankWidth) }
            move(to: hang + center - pipeWidth / 2)
            advance(at, pipeWidth)
        }
        for (column, cell) in cells.enumerated() {
            let inset: CGFloat = switch aligned[column] {
            case .left: 0
            case .center: ((widths[column] - measured[column]) / 2).rounded()
            case .right: widths[column] - measured[column]
            }
            let start = hang + starts[column] + inset
            if column > 0 || leading != nil {
                cross(cell.range.location - 1, after: column - 1, center: starts[column] - gap / 2)
                if let blank = left[column] {
                    move(to: start - blankWidth)
                    advance(blank, blankWidth)
                }
            }
            move(to: start)
            if cell.content.length > 0 { advance(NSMaxRange(cell.content) - 1, measured[column]) }
        }
        if let trailing { cross(trailing, after: cells.count - 1, center: starts[cells.count - 1] + widths[cells.count - 1] + gap / 2) }
        for (at, kern) in kerns {
            let character = text.rangeOfComposedCharacterSequence(at: at)
            let current = styled.attribute(.kern, at: character.location, effectiveRange: nil) as? CGFloat ?? 0
            styled.addAttribute(.kern, value: current + kern, range: character)
        }
        return hang
    }

    /// Hides the line `row` but the text `live` of one of its `cells`, and leaves the hidden text no room and no code
    /// chip: each hidden character kerns back its own advance, as a kern takes a glyph's advance to zero and no further.
    /// The pipes and padding are no caret stops, but an empty cell's first blank is one, where its text will start, and the
    /// other cells' text is, so an arrow across a pipe makes the next cell the caret's.
    private static func hide(_ row: NSRange, but live: NSRange, cells: [(range: NSRange, content: NSRange)], in styled: NSMutableAttributedString) {
        let text = styled.mutableString
        var hidden = IndexSet(integersIn: Range(row)!)
        hidden.remove(integersIn: Range(live)!)
        var skipped = hidden
        for cell in cells {
            skipped.remove(integersIn: Range(cell.content)!)
            if cell.content.length == 0, cell.range.length > 0, text.character(at: cell.range.location) == 0x20 { skipped.remove(cell.range.location) }
        }
        var advances: [String: CGFloat] = [:]
        for part in hidden.rangeView {
            styled.addAttributes([.font: MarkdownStyler.hiddenFont, .foregroundColor: NSColor.clear], range: NSRange(part))
            styled.removeAttribute(.kern, range: NSRange(part))
            styled.removeAttribute(.dewlineCodeChip, range: NSRange(part))
            text.enumerateSubstrings(in: NSRange(part), options: .byComposedCharacterSequences) { character, range, _, _ in
                guard let character else { return }
                let advance = advances[character] ?? styled.attributedSubstring(from: range).size().width
                advances[character] = advance
                styled.addAttribute(.kern, value: -advance, range: range)
            }
        }
        for part in skipped.rangeView { styled.addAttribute(.dewlineSkip, value: true, range: NSRange(part)) }
    }

    /// The cell of a row, by the cells' ranges, that the selection touches first, else the last when the selection starts
    /// past them and the first when not: the caret's cell, which a wrapped table lays its row out for.
    private static func caretCell(_ cells: [NSRange], _ selection: [NSRange]) -> Int? {
        guard let last = cells.last else { return nil }
        return cells.firstIndex { touches($0, selection) } ?? (selection.contains { $0.location > NSMaxRange(last) } ? cells.count - 1 : 0)
    }

    /// The delimiter line's dash runs as cells: the text between two pipes, or a line's end, and its dashes and colons.
    private static func cells(ofDelimiter line: NSRange, in text: NSString) -> [(range: NSRange, content: NSRange)] {
        var cells: [(range: NSRange, content: NSRange)] = []
        var start = line.location
        for at in line.location...NSMaxRange(line) where at == NSMaxRange(line) || text.character(at: at) == 0x7C {
            let range = NSRange(location: start, length: at - start)
            start = at + 1
            var content = range
            while content.length > 0, [0x20, 0x09].contains(text.character(at: content.location)) { content = NSRange(location: content.location + 1, length: content.length - 1) }
            while content.length > 0, [0x20, 0x09].contains(text.character(at: NSMaxRange(content) - 1)) { content.length -= 1 }
            // No cell before a leading pipe or after a trailing one.
            if content.length > 0 || (at < NSMaxRange(line) && range.location > line.location) { cells.append((range, content)) }
        }
        return cells
    }

    /// The body face at the largest half-point size whose ascender to descender fits `line`.
    private func dashFont(for body: NSFont, line: CGFloat) -> NSFont {
        if let dashes, dashes.body == body, dashes.line == line { return dashes.font }
        let size = (2 * line * body.pointSize / (body.ascender - body.descender)).rounded(.down) / 2
        let font = NSFont(descriptor: body.fontDescriptor, size: size) ?? body
        dashes = (body, line, font)
        return font
    }

    /// The delimiter line of a head whose token is `token` and header line `header`: past the header's line break,
    /// so a caret at the header's end is not on it.
    private static func delimiterLine(header: NSRange, token: NSRange) -> NSRange {
        NSRange(location: NSMaxRange(header) + 1, length: max(NSMaxRange(token) - NSMaxRange(header) - 1, 0))
    }

    /// Whether a cell holds a number, optionally signed or with a currency sign, then at most a 3-letter unit or %.
    static func isNumber(_ cell: String) -> Bool {
        var rest = Substring(cell)
        if let sign = rest.first, "+-\u{2212}".contains(sign) { rest = rest.dropFirst() }
        if let currency = rest.first, "$\u{20AC}\u{00A3}\u{00A5}".contains(currency) { rest = rest.dropFirst() }
        let number = rest.prefix { $0.isASCII && ($0.isNumber || $0 == "." || $0 == ",") }
        guard number.first?.isNumber == true, number.last?.isNumber == true else { return false }
        rest = rest.dropFirst(number.count)
        if rest.first == " " { rest = rest.dropFirst() }
        return rest == "%" || (rest.count <= 3 && rest.allSatisfy(\.isLetter))
    }

    /// Column widths that fill `room`: while a column wants no more than an even share of the room left, it keeps what
    /// it wants; the rest share what is left in proportion to what they want, none below its `least`.
    private static func fit(_ wanted: [CGFloat], least: [CGFloat], into room: CGFloat) -> [CGFloat] {
        var widths = [CGFloat?](repeating: nil, count: wanted.count)
        var left = room
        func open() -> [Int] { widths.indices.filter { widths[$0] == nil } }
        while !open().isEmpty {
            let fair = left / CGFloat(open().count)
            let fits = open().filter { wanted[$0] <= fair }
            let taken = fits.map { wanted[$0] }.reduce(0, +)
            let rest = open().filter { !fits.contains($0) }.map { least[$0] }.reduce(0, +)
            // Only while the columns still open keep room for their least widths.
            guard !fits.isEmpty, left - taken >= rest else { break }
            for column in fits { widths[column] = wanted[column] }
            left -= taken
        }
        while !open().isEmpty {
            let share = left / open().map { wanted[$0] }.reduce(0, +)
            let floored = open().filter { least[$0] > wanted[$0] * share }
            guard !floored.isEmpty else {
                for column in open() { widths[column] = wanted[column] * share }
                break
            }
            for column in floored { widths[column] = least[column] }
            left -= floored.map { least[$0] }.reduce(0, +)
        }
        return widths.map { ($0 ?? 0).rounded(.down) }
    }

    /// How tall a fit sets a table's body rows and its head.
    private typealias Rank = (body: CGFloat, head: CGFloat)

    /// Whether `rank` has the shorter body, or as tall a body and the shorter head.
    private static func shorter(_ rank: Rank, than other: Rank) -> Bool {
        rank.body < other.body - 0.5 || (rank.body <= other.body + 0.5 && rank.head < other.head - 0.5)
    }

    /// A wrapped table's cells as drawn, a row short of cells taking empty ones, each measured once at a width and for a
    /// count of lines.
    private final class Measures {
        let cells: [[NSAttributedString]]
        private let line: CGFloat
        private var heights: [[[CGFloat: CGFloat]]]
        private var widths: [[[Int: CGFloat]]]

        init(_ cells: [[NSAttributedString]], count: Int, line: CGFloat) {
            self.cells = cells.map { $0 + Array(repeating: NSAttributedString(), count: max(count - $0.count, 0)) }
            self.line = line
            heights = self.cells.map { $0.map { _ in [:] } }
            widths = self.cells.map { $0.map { _ in [:] } }
        }

        /// The height the cell at `row` and `column` draws at `width`.
        func height(_ row: Int, _ column: Int, _ width: CGFloat) -> CGFloat {
            if let height = heights[row][column][width] { return height }
            let height = cells[row][column].boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height
            heights[row][column][width] = height
            return height
        }

        /// The narrowest whole width at which the cell at `row` and `column` sets in `lines` lines or fewer.
        func width(_ row: Int, _ column: Int, lines: Int) -> CGFloat {
            if let width = widths[row][column][lines] { return width }
            let tallest = CGFloat(lines) * line + 0.5
            let natural = cells[row][column].size().width.rounded(.up)
            var (low, high) = ((natural / CGFloat(lines)).rounded(.down), natural)
            while high - low > 1 {
                let middle = ((low + high) / 2).rounded(.down)
                if height(row, column, middle) <= tallest { high = middle } else { low = middle }
            }
            widths[row][column][lines] = high
            return high
        }

        /// How tall `widths` set the body rows, each as tall as its tallest cell, and the head.
        func rank(_ widths: [CGFloat]) -> Rank {
            let rows = cells.indices.map { row in widths.indices.map { height(row, $0, widths[$0]) }.max() ?? 0 }
            return (rows.dropFirst().reduce(0, +), rows.first ?? 0)
        }
    }

    /// `widths` with a row of `cells` set a line shorter at a time, tallest first, while that ranks the fit shorter: the
    /// columns whose cell sets the row's height take what they need for a line less, first from the width the other
    /// columns hold past what keeps each of their cells' lines, then the rest from one column, which may take a line, never
    /// below its `least` width.
    private static func balance(_ widths: [CGFloat], cells: Measures, least: [CGFloat]) -> [CGFloat] {
        let line = ThemeStore.shared.bodyLineHeight
        var (widths, now) = (widths, cells.rank(widths))
        shorten: while true {
            let heights = cells.cells.indices.map { row in widths.indices.map { cells.height(row, $0, widths[$0]) } }
            let lines = heights.map { row in row.map { Int(($0 / line).rounded()) } }
            let spare = widths.indices.map { column in
                widths[column] - heights.indices.map { cells.width($0, column, lines: max(lines[$0][column], 1)) }.reduce(least[column], max)
            }
            let tallest = heights.map { $0.max() ?? 0 }
            // A candidate measures only the columns it changes.
            func rank(_ moved: [CGFloat]) -> Rank {
                let rows = heights.indices.map { row in moved.indices.map { moved[$0] == widths[$0] ? heights[row][$0] : cells.height(row, $0, moved[$0]) }.max() ?? 0 }
                return (rows.dropFirst().reduce(0, +), rows.first ?? 0)
            }
            for row in heights.indices.sorted(by: { (tallest[$0], $1) > (tallest[$1], $0) }) {
                let count = lines[row].max() ?? 0
                guard count > 1 else { continue }
                let receivers = widths.indices.filter { heights[row][$0] >= tallest[row] - 0.5 }
                var (moved, need) = (widths, CGFloat(0))
                for column in receivers {
                    let more = cells.width(row, column, lines: count - 1) - widths[column]
                    moved[column] += more
                    need += more
                }
                let donors = widths.indices.filter { !receivers.contains($0) }.sorted { spare[$0] > spare[$1] }
                for donor in donors where need > 0 {
                    let given = min(max(spare[donor], 0), need)
                    moved[donor] -= given
                    need -= given
                }
                let candidates = need <= 0 ? [moved] : donors.compactMap { donor -> [CGFloat]? in
                    var single = moved
                    single[donor] -= need
                    return single[donor] >= least[donor] ? single : nil
                }
                guard let best = candidates.map({ ($0, rank($0)) }).min(by: { shorter($0.1, than: $1.1) }), shorter(best.1, than: now) else { continue }
                (widths, now) = best
                continue shorten
            }
            return widths
        }
    }

    /// The narrowest a cell draws: all of it when it has 12 characters or fewer, else its longest word or the longest part
    /// of a code span between its blanks: a path in code breaks at no slash.
    private static func least(_ cell: NSAttributedString, code: [NSRange]) -> CGFloat {
        if cell.string.trimmingCharacters(in: .whitespaces).count <= 12 { return cell.size().width.rounded(.up) }
        let text = cell.string as NSString
        var widest: CGFloat = 0
        for span in code {
            var start = span.location
            for at in span.location...NSMaxRange(span) where at == NSMaxRange(span) || text.character(at: at) == 0x20 {
                if at > start { widest = max(widest, cell.attributedSubstring(from: NSRange(location: start, length: at - start)).size().width) }
                start = at + 1
            }
        }
        text.enumerateSubstrings(in: NSRange(location: 0, length: cell.length), options: .byWords) { _, word, _, _ in
            widest = max(widest, cell.attributedSubstring(from: word).size().width)
        }
        return widest.rounded(.up)
    }

    /// A blank between a number and a unit of 1 to 3 letters.
    private static let unit = try! NSRegularExpression(pattern: "(?<=[0-9]) (?=\\p{L}{1,3}(?!\\p{L}))")

    /// A cell's text, aligned for drawing in its column, its code spans breaking only at their blanks, and a number on the
    /// line of its unit.
    private static func cell(_ text: NSAttributedString, _ alignment: Alignment) -> NSAttributedString {
        let aligned = NSMutableAttributedString(attributedString: text)
        var chips: [NSRange] = []
        aligned.enumerateAttribute(.dewlineCodeChip, in: NSRange(location: 0, length: aligned.length)) { value, run, _ in
            if value != nil { chips.append(run) }
        }
        for match in unit.matches(in: aligned.string, range: NSRange(location: 0, length: aligned.length)) {
            aligned.mutableString.replaceCharacters(in: match.range, with: "\u{00A0}")
        }
        // A word joiner between two characters of a code span that are not blanks, and a zero-width space after a blank,
        // so a line can break there even before a slash or a closing bracket.
        let characters = aligned.mutableString
        for chip in chips.reversed() {
            for at in stride(from: NSMaxRange(chip) - 1, to: chip.location, by: -1) where characters.rangeOfComposedCharacterSequence(at: at).location == at {
                guard ![0x20, 0x09].contains(characters.character(at: at)) else { continue }
                var attributes = aligned.attributes(at: at, effectiveRange: nil)
                attributes[.kern] = nil
                let blank = [0x20, 0x09].contains(characters.character(at: at - 1))
                aligned.insert(NSAttributedString(string: blank ? "\u{200B}" : "\u{2060}", attributes: attributes), at: at)
            }
        }
        guard alignment != .left else { return aligned }
        let style = ThemeStore.shared.paragraphStyle(lineHeight: ThemeStore.shared.bodyLineHeight).mutableCopy() as! NSMutableParagraphStyle
        style.alignment = alignment == .center ? .center : .right
        aligned.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: aligned.length))
        return aligned
    }

    /// The alignment of each column in a delimiter row: `:--` left, `:-:` center, `--:` right, `---` nil.
    static func alignments(_ delimiter: String) -> [Alignment?] {
        var row = Substring(delimiter.trimmingCharacters(in: .whitespacesAndNewlines))
        if row.hasPrefix("|") { row = row.dropFirst() }
        if row.hasSuffix("|") { row = row.dropLast() }
        return row.split(separator: "|", omittingEmptySubsequences: false).map { cell in
            let cell = cell.trimmingCharacters(in: .whitespaces)
            if cell.hasSuffix(":") { return cell.hasPrefix(":") ? .center : .right }
            return cell.hasPrefix(":") ? .left : nil
        }
    }

    /// The lines of a head, its header and delimiter lines, or a row's, in the document.
    private static func lines(_ block: BlockMap.Block) -> [NSRange] {
        guard block.kind == .tableHead || block.kind == .tableRow,
            let token = block.spans.first(where: { $0.kind == .tableHead || $0.kind == .tableRow })?.shifted(by: block.range.location)
        else { return [] }
        return token.kind == .tableHead ? [token.content, delimiterLine(header: token.content, token: token.range)] : [token.range]
    }

    private func block(at location: Int) -> BlockMap.Block? {
        location >= 0 ? map.blocks(in: NSRange(location: location, length: 0)).first : nil
    }

    private func rows(after head: BlockMap.Block) -> [BlockMap.Block] {
        var rows: [BlockMap.Block] = []
        var end = NSMaxRange(head.range)
        while let next = block(at: end), next.range.location == end, next.kind == .tableRow {
            rows.append(next)
            end = NSMaxRange(next.range)
        }
        return rows
    }

    /// The lines of the table holding `location`, from its head to its last row.
    func range(at location: Int) -> NSRange? {
        table(at: location)?.range
    }

    /// The table holding the line at `location`.
    private func table(at location: Int) -> Table? {
        guard var head = block(at: location), head.kind == .tableHead || head.kind == .tableRow else { return nil }
        while head.kind == .tableRow {
            guard let above = block(at: head.range.location - 1), NSMaxRange(above.range) == head.range.location,
                above.kind == .tableHead || above.kind == .tableRow
            else { return nil }
            head = above
        }
        return Table(head: head, rows: rows(after: head))
    }

    private static func touches(_ range: NSRange, _ selection: [NSRange]) -> Bool {
        selection.contains { $0.location <= NSMaxRange(range) && NSMaxRange($0) >= range.location }
    }
}
