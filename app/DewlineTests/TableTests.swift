import AppKit
import Testing
@testable import Dewline

/// An editor in a window that is never ordered front.
@MainActor
private struct Editor {
    let window: NSWindow
    let view: EditorTextView

    init(_ text: String, caret: Int, width: CGFloat = 760, height: CGFloat = 640) {
        let scrollView = EditorTextView.scrollView()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        view = scrollView.documentView as! EditorTextView
        view.string = text
        window.makeFirstResponder(view)
        place(caret)
    }

    func place(_ caret: Int) {
        view.setSelectedRange(NSRange(location: caret, length: 0))
    }

    /// The first occurrence of `string` at or after `from`.
    func find(_ string: String, from: Int = 0) -> NSRange {
        let text = view.string as NSString
        return text.range(of: string, range: NSRange(location: from, length: text.length - from))
    }

    func rect(_ range: NSRange) -> NSRect {
        view.firstRect(forCharacterRange: range, actualRange: nil)
    }

    func rect(_ string: String, from: Int = 0) -> NSRect {
        rect(find(string, from: from))
    }

    func role(at location: Int) -> BlockLine.Role? {
        (view.textStorage!.attribute(.dewlineBlock, at: location, effectiveRange: nil) as? BlockLine)?.role
    }

    /// `rect(range)` in the view.
    func frame(_ range: NSRange) -> NSRect {
        view.convert(window.convertFromScreen(rect(range)), from: nil)
    }

    func frame(_ string: String, from: Int = 0) -> NSRect {
        frame(find(string, from: from))
    }

    /// Where the column's text starts, in the view.
    var edge: CGFloat {
        view.textContainerOrigin.x + (view.textContainer?.lineFragmentPadding ?? 0)
    }

    /// The laid-out fragment of the paragraph holding `location`.
    func fragment(at location: Int) throws -> NSTextLayoutFragment {
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        let at = try #require(content.location(content.documentRange.location, offsetBy: location))
        layout.ensureLayout(for: NSTextRange(location: at))
        return try #require(layout.textLayoutFragment(for: at))
    }

    /// The first line box of the paragraph holding `location`, in the view.
    func lineBox(at location: Int) throws -> NSRect {
        let fragment = try fragment(at: location)
        let line = try #require(fragment.textLineFragments.first)
        return line.typographicBounds.offsetBy(dx: view.textContainerOrigin.x + fragment.layoutFragmentFrame.minX, dy: view.textContainerOrigin.y + fragment.layoutFragmentFrame.minY)
    }

    /// Where CoreText sets the glyph of the character at `location`, in the view: a caret beside a kerned character
    /// stands in the middle of its kern.
    func glyphX(at location: Int) throws -> CGFloat {
        let fragment = try fragment(at: location)
        let content = try #require(view.textLayoutManager?.textContentManager)
        let offset = content.offset(from: fragment.rangeInElement.location, to: try #require(content.location(content.documentRange.location, offsetBy: location)))
        let line = try #require(fragment.textLineFragments.first { NSLocationInRange(offset, $0.characterRange) })
        let typeset = CTLineCreateWithAttributedString(line.attributedString.attributedSubstring(from: line.characterRange))
        for run in CTLineGetGlyphRuns(typeset) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetStringIndices(run, CFRange(), &indices)
            if let glyph = indices.firstIndex(of: offset - line.characterRange.location) {
                return view.textContainerOrigin.x + fragment.layoutFragmentFrame.minX + line.typographicBounds.minX + positions[glyph].x
            }
        }
        throw CocoaError(.featureUnsupported)
    }

    /// The center of the pipe at `location`, in the view.
    func pipeX(at location: Int) throws -> CGFloat {
        let font = try #require(view.textStorage!.attribute(.font, at: location, effectiveRange: nil) as? NSFont)
        return try glyphX(at: location) + NSAttributedString(string: "|", attributes: [.font: font]).size().width / 2
    }

    /// Each drawn cell's box in the view and the index of its row, by its text, in the table rows at `rows`.
    func drawnCells(_ rows: [Int]) throws -> [String: (row: Int, box: NSRect)] {
        let layout = try #require(view.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        var boxes: [String: (row: Int, box: NSRect)] = [:]
        for (index, row) in rows.enumerated() {
            let fragment = try #require(fragment(at: row) as? BlockFragment)
            guard case .table(let rule) = fragment.line.role else { continue }
            let origin = fragment.layoutFragmentFrame.origin
            for cell in rule.cells {
                boxes[cell.text.string] = (index, fragment.frame(of: cell).offsetBy(dx: view.textContainerOrigin.x + origin.x, dy: view.textContainerOrigin.y + origin.y))
            }
        }
        return boxes
    }

    /// The x of a point in the view in `fragment`'s coordinates.
    func x(_ x: CGFloat, in fragment: NSTextLayoutFragment) -> CGFloat {
        x - view.textContainerOrigin.x - fragment.layoutFragmentFrame.minX
    }

    /// The wide table's columns, as wide as its head draws them, and its rows' lines, the head's first.
    func wideTable() throws -> (widths: [CGFloat], lines: [CGFloat]) {
        let fragments = try ["| Endpoint", "| `POST /v1/events`", "| `POST /v1/batch`"].map { try #require(fragment(at: find($0).location) as? BlockFragment) }
        guard case .table(let head) = fragments[0].line.role else { return ([], []) }
        let line = ThemeStore.shared.bodyLineHeight
        return (head.cells.map(\.width), try fragments.map { try #require($0.textLineFragments.first).typographicBounds.height / line })
    }

    /// Runs `edit` in its own undo group, as an event would.
    func edit(_ edit: () -> Void) {
        let undo = view.styler.undoManager
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        edit()
        undo.endUndoGrouping()
    }
}

/// A layout fragment drawn on its own, in Tidewater's light colors, at `scale` pixels a point.
@MainActor
private struct Drawn {
    let bounds: CGRect
    let scale: CGFloat
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init(_ fragment: NSTextLayoutFragment, scale: CGFloat = 4) throws {
        bounds = fragment.renderingSurfaceBounds.union(CGRect(origin: .zero, size: fragment.layoutFragmentFrame.size)).integral
        self.scale = scale
        width = Int(bounds.width * scale)
        height = Int(bounds.height * scale)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        let origin = CGPoint(x: -bounds.minX, y: -bounds.minY)
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance { fragment.draw(at: origin, in: context) }
        let data = try #require(context.data)
        pixels = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    /// The premultiplied red, green, blue and alpha of the pixel at a point in the fragment.
    func pixel(x: CGFloat, y: CGFloat) -> [CGFloat] {
        let at = (Int((y - bounds.minY) * scale) * width + Int((x - bounds.minX) * scale)) * 4
        return pixels[at..<at + 4].map { CGFloat($0) / 255 }
    }

    /// The tops of the pixel rows, in the fragment's points, inked between `left` and `right` and from `top` to `bottom`.
    func inked(left: CGFloat, right: CGFloat, top: CGFloat = -.infinity, bottom: CGFloat = .infinity) -> [CGFloat] {
        let columns = max(Int((left - bounds.minX) * scale), 0)..<min(Int((right - bounds.minX) * scale), width)
        return (0..<height).map { bounds.minY + CGFloat($0) / scale }.enumerated().filter { row, y in
            y >= top && y < bottom && columns.contains { pixels[(row * width + $0) * 4 + 3] > 0 }
        }.map(\.element)
    }

    /// The center of what is inked between `left` and `right`, in the fragment's points.
    func center(left: CGFloat, right: CGFloat) -> CGPoint? {
        let rows = inked(left: left, right: right)
        let columns = (max(Int((left - bounds.minX) * scale), 0)..<min(Int((right - bounds.minX) * scale), width)).filter { column in
            (0..<height).contains { pixels[($0 * width + column) * 4 + 3] > 0 }
        }
        guard let top = rows.first, let bottom = rows.last, let first = columns.first, let last = columns.last else { return nil }
        return CGPoint(x: bounds.minX + CGFloat(first + last + 1) / 2 / scale, y: (top + bottom + 1 / scale) / 2)
    }
}

/// The relative luminance of an sRGB color.
private func luminance(_ rgb: [CGFloat]) -> CGFloat {
    let linear = rgb.prefix(3).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
}

/// The attributes whose values differ between two versions of a text, by key.
private func changedKeys(_ before: NSAttributedString, _ after: NSAttributedString) -> Set<NSAttributedString.Key> {
    var keys: Set<NSAttributedString.Key> = []
    for at in 0..<before.length {
        let old = before.attributes(at: at, effectiveRange: nil), new = after.attributes(at: at, effectiveRange: nil)
        for key in Set(old.keys).union(new.keys) where !((old[key] as AnyObject?)?.isEqual(new[key]) ?? (new[key] == nil)) {
            keys.insert(key)
        }
    }
    return keys
}

@MainActor
struct TableTests {
    static let text = "Intro\n\n| Name | Qty | Note |\n|:-----|----:|:----:|\n| apple | 3 | ok |\n| kiwi fruit | 12 | fine one |\n\nAfter\n"

    @Test func columnsAlignFromTheWidestCell() throws {
        let editor = Editor(Self.text, caret: 0)
        #expect(editor.view.string == Self.text)
        let gap = (MarkdownStyler.bodyFont.pointSize * 1.5).rounded()
        let head = editor.find("| Name")
        // A caret position splits the kern before it, so a cell's start is its end less its laid-out width.
        func cell(_ string: String, skip: Int = 0) -> (start: CGFloat, end: CGFloat) {
            var range = editor.find(string)
            range = NSRange(location: range.location + skip, length: range.length - 2 * skip)
            let end = editor.rect(range).maxX
            return (end - editor.view.textStorage!.attributedSubstring(from: range).size().width, end)
        }
        // Left: every cell starts at the column's start.
        let name = cell("Name"), apple = cell("apple"), kiwi = cell("kiwi fruit")
        #expect(abs(apple.start - name.start) <= 0.5 && abs(kiwi.start - name.start) <= 0.5)
        // The leading pipe and its blank sit left of the first cell; padding past one blank beside a pipe takes no room.
        #expect(editor.rect(NSRange(location: head.location, length: 2)).maxX <= name.start + 0.5)
        let padded = Editor("| a   | b |\n|-----|---|\n|   c | d |\n", caret: 0)
        for surplus in [NSRange(location: padded.find("a   |").location + 1, length: 2), NSRange(location: padded.find("|   c").location + 2, length: 2)] {
            #expect(padded.rect(surplus).width <= 0.5, "\(surplus) is \(padded.rect(surplus)), its line \((0..<12).map { padded.rect(NSRange(location: surplus.location - 3 + $0, length: 1)) })")
        }
        // Right: every cell ends at the column's end, which the widest cell sets.
        let qty = cell("Qty"), three = cell(" 3 ", skip: 1), twelve = cell("12")
        #expect(abs(three.end - qty.end) <= 0.5 && abs(twelve.end - qty.end) <= 0.5)
        let first = (kiwi.end - kiwi.start).rounded(.up)
        let second = max(qty.end - qty.start, twelve.end - twelve.start).rounded(.up)
        #expect(abs(qty.end - (name.start + first + gap + second)) <= 1)
        // Center: every cell's middle is the column's, the widest cell's.
        let note = cell("Note"), ok = cell("ok"), fine = cell("fine one")
        let middle = (fine.start + fine.end) / 2
        #expect(abs((note.start + note.end) / 2 - middle) <= 1 && abs((ok.start + ok.end) / 2 - middle) <= 1)
        #expect(abs(fine.start - (qty.end + gap)) <= 1)
        // One rule, across under the head, whose delimiter row collapses so the head sits a row's pitch above the first row.
        guard case .table(let rule)? = editor.role(at: editor.find("| apple").location) else { Issue.record("no rule on a row"); return }
        #expect(!rule.across)
        guard case .table(let under)? = editor.role(at: editor.find("|:---").location) else { Issue.record("no rule under the head"); return }
        #expect(under.across && under.width == rule.width)
        let (headY, appleY, kiwiY) = (editor.rect("Name").minY, editor.rect("apple").minY, editor.rect("kiwi").minY)
        #expect(abs(abs(headY - appleY) - abs(appleY - kiwiY)) <= 1)
        #expect(abs(abs(appleY - kiwiY) - 1.5 * ThemeStore.shared.bodyLineHeight) <= 0.5)
        #expect(Tables.alignments("|:-----|----:|:----:|---|") == [.left, .right, .center, nil])
        #expect(editor.view.string == Self.text)
    }

    @Test func theCaretsRowShowsItsSource() throws {
        let editor = Editor(Self.text, caret: 0)
        let storage = try #require(editor.view.textStorage)
        let syntax = ThemeStore.shared.color(.syntax)
        let row = editor.find("| apple")
        let other = editor.find("| kiwi")
        func pipe(_ at: Int) -> (width: CGFloat, color: NSColor?) {
            (editor.rect(NSRange(location: at, length: 1)).width, storage.attribute(.foregroundColor, at: at, effectiveRange: nil) as? NSColor)
        }
        // Every row keeps its pipes' room, clear.
        let clear = pipe(row.location)
        #expect(clear.width > 2 && clear.color == .clear)
        let cells = ["apple", "3", "ok"].map { editor.find($0, from: row.location).location }
        func xs() throws -> [CGFloat] { try cells.map { try editor.glyphX(at: $0) } }
        let elsewhere = try xs()
        editor.place(editor.find("apple").location + 2)
        let shown = pipe(row.location)
        #expect(abs(shown.width - clear.width) <= 0.5 && shown.color == syntax)
        guard case .table? = editor.role(at: row.location) else { Issue.record("the caret's row lost its layout"); return }
        let caretRow = try xs()
        #expect(zip(caretRow, elsewhere).allSatisfy { abs($0 - $1) <= 0.5 }, "cells at \(caretRow), \(elsewhere) with the caret elsewhere")
        let otherPipe = pipe(other.location)
        #expect(abs(otherPipe.width - clear.width) <= 0.5 && otherPipe.color == .clear)
        // The caret on the head leaves the delimiter line a rule; on the delimiter line its dashes show, in its height.
        let delimiter = editor.find("|:---")
        let height = try editor.fragment(at: delimiter.location).layoutFragmentFrame.height
        #expect(editor.rect(NSRange(location: delimiter.location, length: 2)).width <= 0.5)
        editor.place(editor.find("Name").location)
        #expect(editor.rect(NSRange(location: delimiter.location, length: 2)).width <= 0.5)
        guard case .table(let rule)? = editor.role(at: delimiter.location) else { Issue.record("no rule under the head"); return }
        #expect(rule.across)
        let hidden = pipe(row.location)
        #expect(abs(hidden.width - clear.width) <= 0.5 && hidden.color == .clear)
        editor.place(delimiter.location + 2)
        #expect(storage.attribute(.foregroundColor, at: delimiter.location + 2, effectiveRange: nil) as? NSColor == syntax)
        #expect(editor.rect(NSRange(location: delimiter.location + 2, length: 1)).width > 2)
        #expect(abs(try editor.fragment(at: delimiter.location).layoutFragmentFrame.height - height) <= 0.5)
        guard case .table(let shownRule)? = editor.role(at: delimiter.location) else { Issue.record("no layout on the delimiter line"); return }
        #expect(!shownRule.across)
        editor.place(0)
        #expect(editor.rect(NSRange(location: delimiter.location, length: 2)).width <= 0.5)
        #expect(editor.view.string == Self.text)
    }

    @Test func columnsOnlyWidenWhileTyping() {
        let editor = Editor(Self.text, caret: 0)
        let view = editor.view
        func qtyEnd() -> CGFloat { editor.rect("Qty").maxX }
        let start = qtyEnd()
        // Shortening the widest cell keeps the column while the caret stays in the table.
        editor.place(NSMaxRange(editor.find("kiwi fruit")))
        for _ in 0..<6 { editor.edit { view.deleteBackward(nil) } }
        #expect(view.string.contains("| kiwi | 12 |"))
        #expect(abs(qtyEnd() - start) <= 0.5)
        // Leaving the table fits the columns again.
        editor.place(0)
        #expect(qtyEnd() < start - 10)
        // Typing a longer cell widens them at once.
        let narrow = qtyEnd()
        editor.place(NSMaxRange(editor.find("kiwi")))
        editor.edit { view.insertText(" and a much longer name", replacementRange: view.selectedRange()) }
        #expect(qtyEnd() > start + 10)
        #expect(qtyEnd() > narrow)
    }

    @Test func tablesAndCodeRunPastTheMeasure() throws {
        let columns = 1...7
        let table = "| " + columns.map { "column \($0)" }.joined(separator: " | ") + " |\n|" + String(repeating: "---|", count: columns.count)
            + "\n| " + columns.map { "cell \($0)" }.joined(separator: " | ") + " |\n"
        let code = String(repeating: "let x = 1; ", count: 7) + "done"
        let prose = String(repeating: "word ", count: 40) + "last"
        let editor = Editor("Intro\n\n\(table)\n```\n\(code)\n```\n\n\(prose)\n", caret: 0, width: 1200)
        let view = editor.view
        let container = try #require(view.textContainer)
        func frame(_ string: String) -> NSRect {
            view.convert(editor.window.convertFromScreen(editor.rect(string)), from: nil)
        }
        let start = view.textContainerOrigin.x + container.lineFragmentPadding
        let measure = start + container.column - 2 * container.lineFragmentPadding
        let edge = view.bounds.width - 32
        #expect(container.column < container.size.width)
        // The table keeps its natural columns, one line per row, past the measure and inside the right margin.
        let row = editor.find("| cell 1").location
        guard case .table(let rule)? = editor.role(at: row) else { Issue.record("no rule on the row"); return }
        #expect(rule.cells.isEmpty)
        #expect(start + rule.width > measure && start + rule.width <= edge)
        let layout = try #require(view.textLayoutManager)
        let location = try #require(layout.location(layout.documentRange.location, offsetBy: row))
        layout.ensureLayout(for: NSTextRange(location: location))
        let fragment = try #require(layout.textLayoutFragment(for: location))
        #expect(view.textContainerOrigin.x + fragment.layoutFragmentFrame.maxX > measure)
        #expect(frame("column 7").maxX > measure && frame("cell 7").maxX > measure && frame("cell 7").maxX <= edge)
        #expect(abs(frame("column 1").minY - frame("column 7").minY) < 1)
        // A code line runs on in its widened well; prose wraps at the measure.
        #expect(frame("done").maxX > measure && abs(frame("done").minY - frame("let").minY) < 1)
        let well = try #require(view.textStorage!.attribute(.dewlineCode, at: editor.find("let").location, effectiveRange: nil) as? CodeWell)
        let drawn = view.codeWell(well, top: frame("let"), bottom: frame("done"))
        #expect(drawn.maxX > frame("done").maxX && drawn.maxX <= edge)
        #expect(frame("last").maxX <= measure + 1 && frame("last").minY > frame("word").minY)
        #expect(view.string.hasPrefix("Intro\n\n| column 1 |"))
    }

    /// The fixture's Backoff and Setting tables under their heading, and its table wider than a 900 pt window's column.
    static let backoff = """
        ## Backoff

        | Attempt | Wait | Elapsed | Notes |
        |--:|--:|--:|---|
        | 1 | 2 s | 2 s | First retry is fast so a blip costs nothing |
        | 4 | 16 s | 30 s | |
        | 8 | 256 s | 8.5 min | Most transient failures clear by here |
        | 12 | 1 h | 2.1 h | Parked after this attempt |

        | Setting | Default | Range | Where |
        |---|:-:|---|---|
        | `max_attempts` | 12 | 1\u{2013}20 | `config/retry.toml` |
        | `max_backoff` | 3600 s | 1\u{2013}3600 s | per subscriber, [API](https://example.com/api) |
        | `jitter` | 0.1 | 0\u{2013}0.5 | `config/retry.toml` |

        The table below is wider than the text column on purpose.

        | Endpoint | Owner | Behavior on 5xx | Behavior on timeout | Escalation when the subscriber stays down for more than an hour |
        |---|---|---|---|---|
        | `POST /v1/events` | platform | retry with backoff, record the status code and the first 200 bytes of the body | retry with backoff after a 10 s connect timeout | page platform on-call, then email the subscriber's listed contact |
        | `POST /v1/batch` | ingest | split the batch in half and retry each half | retry the whole batch once, then split | open a ticket in the ingest queue |

        """

    /// Whether the settings are a fresh install's, which the spec's numbers are measured at.
    static var defaults: Bool {
        let store = ThemeStore.shared
        return store.bodySize == 16 && store.lineHeight == 1.5 && store.bodyFace == "Seravek"
    }

    /// T1: the caret's row changes the color of its pipes and nothing else.
    @Test func theCaretsRowOnlyColorsItsPipes() throws {
        let editor = Editor(Self.backoff, caret: (Self.backoff as NSString).range(of: "The table below").location)
        let storage = try #require(editor.view.textStorage)
        let text = storage.string as NSString
        let row = text.lineRange(for: editor.find("| 8 | 256 s |"))
        let cells = ["8", "256 s", "8.5 min", "Most"].map { editor.find($0, from: row.location).location }
        let pipes = (row.location..<NSMaxRange(row)).filter { text.character(at: $0) == 0x7C }
        func xs() throws -> [CGFloat] { try cells.map { try editor.glyphX(at: $0) } }
        func widths() -> [CGFloat] { pipes.map { editor.rect(NSRange(location: $0, length: 1)).width } }
        func colors() -> [NSColor?] { pipes.map { storage.attribute(.foregroundColor, at: $0, effectiveRange: nil) as? NSColor } }
        let (x, width) = (try xs(), widths())
        #expect(width.allSatisfy { $0 > 2 } && colors().allSatisfy { $0 == .clear })
        let before = NSAttributedString(attributedString: storage)
        editor.place(editor.find("256").location + 1)
        let caretRow = try xs()
        #expect(zip(caretRow, x).allSatisfy { abs($0 - $1) <= 0.5 }, "cells at \(caretRow), \(x) with the caret elsewhere")
        #expect(zip(widths(), width).allSatisfy { abs($0 - $1) <= 0.5 })
        #expect(colors().allSatisfy { $0 == ThemeStore.shared.color(.syntax) })
        guard case .table? = editor.role(at: row.location) else { Issue.record("the caret's row lost its layout"); return }
        let changed = changedKeys(before, storage)
        #expect(changed == [.foregroundColor], "\(changed)")
    }

    /// T1b: a click past a cell's text puts the caret after it, typing there keeps the padding, and Right crosses the pipe
    /// to the next cell's text.
    @Test func aClickPastACellsTextTypesAfterItAndRightCrossesToTheNextCell() throws {
        let editor = Editor("| Name   | Qty |\n|--------|----:|\n| apple  |   3 |\n", caret: 0)
        let view = editor.view
        let apple = editor.frame("apple")
        let point = view.convert(NSPoint(x: apple.maxX + 10, y: apple.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: editor.window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
        }
        // Through the application's queue, so the click is the current event, as a real one is.
        NSApp.postEvent(try mouse(.leftMouseDown), atStart: true)
        let down = try #require(NSApp.nextEvent(matching: .leftMouseDown, until: .distantPast, inMode: .default, dequeue: true))
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
        view.mouseDown(with: down)
        #expect(view.selectedRange() == NSRange(location: NSMaxRange(editor.find("apple")), length: 0))
        editor.edit { view.insertText("x", replacementRange: view.selectedRange()) }
        #expect(view.string == "| Name   | Qty |\n|--------|----:|\n| applex  |   3 |\n")
        // Right comes as a key, so the caret stops see a key and not the click.
        func right() throws {
            let key = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: editor.window.windowNumber, context: nil, characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124
            ))
            NSApp.postEvent(key, atStart: true)
            view.keyDown(with: try #require(NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true)))
        }
        let line = editor.find("| applex  |   3 |")
        try right()
        #expect(view.selectedRange() == NSRange(location: editor.find("3", from: line.location).location, length: 0))
        editor.place(editor.find("applex").location)
        var carets: [CGFloat] = []
        for _ in 0..<30 where NSLocationInRange(view.selectedRange().location, line) {
            carets.append(editor.rect(view.selectedRange()).minX)
            try right()
        }
        #expect(carets.count > 2 && zip(carets, carets.dropFirst()).allSatisfy { $1 >= $0 - 0.5 }, "carets at \(carets)")
        // A blank typed after a cell's text holds the caret for the word after it.
        editor.place(NSMaxRange(editor.find("applex")))
        for typed in [" ", "y"] { editor.edit { view.insertText(typed, replacementRange: view.selectedRange()) } }
        #expect(view.string == "| Name   | Qty |\n|--------|----:|\n| applex y  |   3 |\n")
    }

    /// T2: rows 1.5 lines apart, a 1 pt rule in the half-line delimiter line, a fainter one-pixel hairline between body
    /// rows, the table's gaps to its neighbors, and wrapped cells set at the height text sets in its row.
    @Test func rowsStandHalfALineApartBetweenTheirRules() throws {
        let editor = Editor(Self.backoff, caret: 0, width: 900)
        let view = editor.view
        let line = ThemeStore.shared.bodyLineHeight
        let rows = ["| Attempt", "| 1 |", "| 4 |", "| 8 |", "| 12 |"].map { editor.find($0).location }
        let baselines = try rows.map { try #require(view.baseline(at: $0 + 2)) }
        for (above, below) in zip(baselines, baselines.dropFirst()) {
            #expect(abs(below - above - 1.5 * line) <= 0.5, "baselines \(above) and \(below)")
        }
        var paper: [CGFloat] = []
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
            let color = ThemeStore.shared.color(.paper).usingColorSpace(.sRGB)!
            paper = [color.redComponent, color.greenComponent, color.blueComponent]
        }
        func contrast(_ pixel: [CGFloat]) -> CGFloat {
            (luminance(paper) - luminance((0..<3).map { pixel[$0] + paper[$0] * (1 - pixel[3]) })) / luminance(paper)
        }
        let delimiter = try #require(editor.fragment(at: editor.find("|--:|").location) as? BlockFragment)
        #expect(abs(delimiter.layoutFragmentFrame.height - line / 2) <= 0.5)
        let ruled = try Drawn(delimiter)
        let middle = delimiter.lineTop + (line / 4).rounded()
        let rule = ruled.inked(left: delimiter.tableStart + 1, right: delimiter.tableStart + 40)
        #expect(rule == (0..<Int(ruled.scale)).map { middle - 0.5 + CGFloat($0) / ruled.scale }, "the rule's rows \(rule) about \(middle)")
        let ruleContrast = contrast(ruled.pixel(x: delimiter.tableStart + 20, y: middle))
        for row in rows.dropFirst(2) {
            let fragment = try #require(editor.fragment(at: row) as? BlockFragment)
            #expect(abs(fragment.lineTop - line / 2) <= 0.5)
            let drawn = try Drawn(fragment)
            let hairline = drawn.inked(left: fragment.tableStart + 1, right: fragment.tableStart + 40, top: 0, bottom: fragment.lineTop)
            #expect(hairline.count == 1 && abs((hairline.first ?? 0) - fragment.lineTop / 2) <= 0.5, "the hairline's rows \(hairline)")
            let faint = contrast(drawn.pixel(x: fragment.tableStart + 20, y: hairline.first ?? 0))
            #expect(faint > 0 && faint <= ruleContrast * 2 / 3, "hairline \(faint) against the rule's \(ruleContrast)")
            guard case .table(let rowRule) = fragment.line.role else { Issue.record("no rule on a body row"); return }
            let end = fragment.tableStart + rowRule.width
            #expect(drawn.inked(left: end - 40, right: end - 1, top: 0, bottom: fragment.lineTop) == hairline, "the hairline's right end")
            #expect(fragment.renderingSurfaceBounds.maxX >= end, "bounds \(fragment.renderingSurfaceBounds) short of the hairline's end at \(end)")
        }
        let heading = try editor.lineBox(at: 0), head = try editor.lineBox(at: rows[0])
        #expect(abs(head.minY - heading.maxY - line / 2) <= 0.5)
        let last = try editor.lineBox(at: rows[4]), setting = try editor.lineBox(at: editor.find("| Setting").location)
        #expect(abs(setting.minY - last.maxY - line) <= 0.5)
        // The wide table draws its cells, their text as far below its row's top as an unwrapped row's.
        let wide = try #require(editor.fragment(at: editor.find("| `POST /v1/events`").location) as? BlockFragment)
        guard case .table(let wrapped) = wide.line.role, wrapped.cells.count == 5 else { Issue.record("the wide table does not wrap at 900"); return }
        let platform = wrapped.cells[1]
        let drawnTop = try Drawn(wide).inked(left: wide.tableStart + platform.x, right: wide.tableStart + platform.x + platform.width, top: wide.lineTop).first
        let escalation = try #require(wrapped.cells.last)
        let escalationEnd = wide.tableStart + escalation.x + escalation.width
        #expect(try Drawn(wide).center(left: wide.tableStart + escalation.x, right: escalationEnd) != nil, "the last column draws no text")
        #expect(wide.renderingSurfaceBounds.maxX >= escalationEnd, "bounds \(wide.renderingSurfaceBounds) short of the last column's end at \(escalationEnd)")
        let plain = try #require(editor.fragment(at: rows[1]) as? BlockFragment)
        let notes = editor.frame("First retry is fast so a blip costs nothing")
        let plainTop = try Drawn(plain).inked(left: editor.x(notes.minX, in: plain), right: editor.x(notes.maxX, in: plain), top: plain.lineTop).first
        let (drawnInk, plainInk) = (try #require(drawnTop) - wide.lineTop, try #require(plainTop) - plain.lineTop)
        #expect(abs(drawnInk - plainInk) <= 0.5, "drawn text \(drawnInk) below its row's top, unwrapped \(plainInk)")
    }

    /// Item 6: in the Setting and the Attempt tables the head rule and a body hairline run from the table's start to a
    /// chip's pad past its end, and the code chip that opens the Setting table's first column keeps its ground in its
    /// cell.
    @Test func theRulesReachPastTheChips() throws {
        let editor = Editor(Self.backoff, caret: 0, width: 1440, height: 900)
        let view = editor.view
        let pad = MarkdownStyler.chipPad
        for row in ["|---|:-:|", "| `max_backoff`", "|--:|", "| 4 |"] {
            let fragment = try #require(editor.fragment(at: editor.find(row).location) as? BlockFragment)
            guard case .table(let rule) = fragment.line.role else { Issue.record("no rule on \(row)"); continue }
            let drawn = try Drawn(fragment)
            let middle = (try #require(fragment.textLineFragments.first).typographicBounds.height / 2).rounded()
            let y = try rule.kind == .delimiter ? fragment.lineTop + middle : #require(drawn.inked(left: fragment.tableStart + 1, right: fragment.tableStart + 40, top: 0, bottom: fragment.lineTop).first)
            let inked = stride(from: drawn.bounds.minX, to: drawn.bounds.maxX, by: 1 / drawn.scale).filter { drawn.pixel(x: $0, y: y)[3] > 0 }
            let origin = view.textContainerOrigin.x + fragment.layoutFragmentFrame.minX
            let (left, right) = (origin + (inked.first ?? .infinity), origin + (inked.last ?? -.infinity) + 1 / drawn.scale)
            let (start, end) = (origin + fragment.tableStart, origin + fragment.tableStart + rule.width)
            #expect(abs(left - start) <= 0.5 && abs(right - end - pad) <= 0.5, "\(row)'s rule from \(left) to \(right), the table from \(start) to \(end)")
        }
        let cell = try #require(editor.fragment(at: editor.find("| `max_attempts`").location) as? BlockFragment)
        let start = view.textContainerOrigin.x + cell.layoutFragmentFrame.minX + cell.tableStart
        let chip = try #require(view.codeChips(in: editor.find("`max_attempts`")).first).rect
        #expect(abs(chip.minX - start) <= 0.5, "the chip from \(chip.minX), its cell from \(start)")
    }

    /// Item 7: a table's last body row closes it with the head's rule, 1 pt centered a quarter line below it, and no
    /// other row does. At Line height 1.6, where a quarter line is 6.375 pt, the rule still fills two whole device pixels
    /// at 2x.
    @Test func onlyTheLastRowCloses() throws {
        let store = ThemeStore.shared
        let height = store.lineHeight
        defer { store.lineHeight = height }
        for lineHeight in [height, 1.6] {
            store.lineHeight = lineHeight
            let editor = Editor(Self.backoff, caret: 0, width: 1440, height: 900)
            let line = store.bodyLineHeight
            let tables = [
                ["| Attempt", "|--:|", "| 1 |", "| 4 |", "| 8 |", "| 12 |"], ["| Setting", "|---|:-:|", "| `max_attempts`", "| `max_backoff`", "| `jitter`"],
                ["| Endpoint", "|---|---|---|---|---|", "| `POST /v1/events`", "| `POST /v1/batch`"],
            ]
            for rows in tables {
                let delimiter = try #require(editor.fragment(at: editor.find(rows[1]).location) as? BlockFragment)
                let head = try Drawn(delimiter, scale: 2).pixel(x: delimiter.tableStart + 20, y: delimiter.lineTop + (line / 4).rounded())
                for row in rows {
                    let fragment = try #require(editor.fragment(at: editor.find(row).location) as? BlockFragment)
                    guard case .table(let rule) = fragment.line.role else { Issue.record("no rule on \(row)"); continue }
                    let last = row == rows.last
                    #expect(rule.closes == last, "\(row) closes: \(rule.closes)")
                    let foot = fragment.layoutFragmentFrame.height
                    let drawn = try Drawn(fragment, scale: 2)
                    let below = drawn.inked(left: fragment.tableStart + 1, right: fragment.tableStart + 40, top: foot)
                    guard last else {
                        #expect(below.isEmpty, "\(row) inks \(below) below its foot at \(foot)")
                        continue
                    }
                    let middle = ((below.first ?? 0) + (below.last ?? 0) + 1 / drawn.scale) / 2
                    let ink = below.map { drawn.pixel(x: fragment.tableStart + 20, y: $0) }
                    #expect(
                        below.count == 2 && abs(middle - foot - line / 4) <= 0.25 && ink.allSatisfy { zip($0, head).allSatisfy { abs($0 - $1) <= 0.02 } },
                        "\(row) inks \(below) below its foot at \(foot), \(ink) against the head rule's \(head), at Line height \(lineHeight)")
                }
            }
        }
    }

    /// T3: with the caret on the head the delimiter line stays a rule; on the delimiter line its pipes take the rows'
    /// places and each dash run starts at its column, in syntax color, small enough for its half line.
    @Test func theDelimiterLineShowsItsDashesInTheirColumns() throws {
        let editor = Editor(Self.text, caret: 0)
        let storage = try #require(editor.view.textStorage)
        let text = Self.text as NSString
        let gap = (MarkdownStyler.bodyFont.pointSize * 1.5).rounded()
        let delimiter = editor.find("|:-----|----:|:----:|")
        let head = editor.find("| Name | Qty | Note |")
        func pipes(_ line: NSRange) throws -> [CGFloat] {
            try (line.location..<NSMaxRange(line)).filter { text.character(at: $0) == 0x7C }.map { try editor.pipeX(at: $0) }
        }
        let columns = try pipes(head)
        #expect(abs(columns[0] - (editor.edge - gap / 2)) <= 0.5, "the leading pipe at \(columns[0]) for the edge at \(editor.edge)")
        let height = try editor.fragment(at: delimiter.location).layoutFragmentFrame.height
        editor.place(editor.find("Name").location)
        #expect(editor.rect(delimiter).width <= 0.5)
        guard case .table(let rule)? = editor.role(at: delimiter.location), rule.across else { Issue.record("no rule under the head"); return }
        editor.place(delimiter.location + 2)
        let font = try #require(storage.attribute(.font, at: delimiter.location + 2, effectiveRange: nil) as? NSFont)
        let body = MarkdownStyler.bodyFont
        let fitted = (ThemeStore.shared.bodyLineHeight * body.pointSize / (body.ascender - body.descender)).rounded(.down) / 2
        #expect(font.pointSize == fitted && font.familyName == body.familyName)
        if Self.defaults { #expect(fitted == 9.5) }
        #expect(storage.attribute(.foregroundColor, at: delimiter.location + 2, effectiveRange: nil) as? NSColor == ThemeStore.shared.color(.syntax))
        let shown = try pipes(delimiter)
        #expect(shown.count == columns.count && zip(shown, columns).allSatisfy { abs($0 - $1) <= 0.5 }, "pipes at \(shown), the rows' at \(columns)")
        let starts = [editor.edge] + columns.dropFirst().dropLast().map { $0 + gap / 2 }
        for (run, start) in zip([":-----", "----:", ":----:"], starts) {
            let x = try editor.glyphX(at: editor.find(run, from: delimiter.location).location)
            #expect(abs(x - start) <= 0.5, "\(run) at \(x), its column at \(start)")
        }
        #expect(abs(try editor.fragment(at: delimiter.location).layoutFragmentFrame.height - height) <= 0.5)
    }

    /// T4: every cell sets its figures tabular in a face that has them, and keeps the face's own in one that does not.
    @Test func cellsTakeTabularFiguresWhenTheFaceHasThem() throws {
        let store = ThemeStore.shared
        let face = store.bodyFace
        defer { store.bodyFace = face }
        for name in ["Seravek", "Charter", "Avenir Next"] {
            store.bodyFace = name
            let editor = Editor(Self.backoff, caret: 0)
            let storage = try #require(editor.view.textStorage)
            let body = MarkdownStyler.bodyFont
            #expect(body.familyName == name)
            let monospaced = (CTFontCopyFeatures(body) as? [[String: Any]] ?? []).contains { feature in
                feature[kCTFontFeatureTypeIdentifierKey as String] as? Int == kNumberSpacingType
                    && (feature[kCTFontFeatureTypeSelectorsKey as String] as? [[String: Any]] ?? []).contains {
                        $0[kCTFontFeatureSelectorIdentifierKey as String] as? Int == kMonospacedNumbersSelector
                    }
            }
            for cell in ["Attempt", "1", "256 s", "8.5 min", "First retry", "Default", "3600 s", "0.1"] {
                let font = try #require(storage.attribute(.font, at: editor.find(cell).location, effectiveRange: nil) as? NSFont)
                let settings = font.fontDescriptor.object(forKey: .featureSettings) as? [[NSFontDescriptor.FeatureKey: Any]] ?? []
                let tabular = settings.contains {
                    $0[.typeIdentifier] as? Int == kNumberSpacingType && $0[.selectorIdentifier] as? Int == kMonospacedNumbersSelector
                }
                #expect(tabular == monospaced && font.familyName == name, "\(cell) in \(font) with \(name) as the body face")
            }
        }
    }

    /// T6: a column of numbers with at most a 3-letter unit or a percent sign aligns right; a longer word keeps it left.
    @Test func numbersWithShortUnitsAlignRight() {
        let editor = Editor("| Count | Wait | Change |\n|---|---|---|\n| 3 apples | 8.5 min | -5 |\n| 3 | 1 h | $5 |\n| 2 | 30 s | 12% |\n", caret: 0)
        let apples = editor.rect("3 apples"), three = editor.rect(NSRange(location: editor.find("| 3 |").location + 2, length: 1))
        #expect(abs(apples.minX - three.minX) <= 0.5 && abs(apples.maxX - three.maxX) > 10)
        let minutes = editor.rect("8.5 min"), hour = editor.rect("1 h"), seconds = editor.rect("30 s")
        #expect(abs(minutes.maxX - hour.maxX) <= 0.5 && abs(minutes.maxX - seconds.maxX) <= 0.5)
        let minus = editor.rect("-5"), dollars = editor.rect("$5"), percent = editor.rect("12%")
        #expect(abs(minus.maxX - dollars.maxX) <= 0.5 && abs(minus.maxX - percent.maxX) <= 0.5)
        #expect(["256 s", "8.5 min", "-5", "$5", "12%", "1,024"].allSatisfy(Tables.isNumber))
        #expect(!["3 apples", "v2", "1.", "", "12 %s"].contains(where: Tables.isNumber))
    }

    /// T8: a task's box is 0.75 em square, centered on the x of a bullet beside it and standing on its label's baseline,
    /// at each depth.
    @Test func aTaskBoxSitsOnASiblingBulletsCenter() throws {
        let text = "- one\n- [ ] two\n  - three\n  - [x] four\n\nEnd\n"
        let editor = Editor(text, caret: text.utf16.count)
        let side = (0.75 * ThemeStore.shared.bodySize).rounded()
        for (bullet, word, task, label) in [("- one", "one", "- [ ] two", "two"), ("  - three", "three", "  - [x] four", "four")] {
            let item = try editor.fragment(at: editor.find(bullet).location)
            let drawn = try Drawn(item)
            let dot = try #require(drawn.center(left: drawn.bounds.minX, right: editor.x(editor.frame(word).minX, in: item) - 1))
            let fragment = try #require(editor.fragment(at: editor.find(task).location) as? BlockFragment)
            let box = try #require(fragment.taskBoxRect)
            #expect(box.width == side && box.height == side)
            #expect(abs(fragment.layoutFragmentFrame.minX + box.midX - (item.layoutFragmentFrame.minX + dot.x)) <= 0.5, "\(task)'s box at \(box), the bullet at \(dot)")
            let baseline = try #require(editor.view.baseline(at: editor.find(label).location))
            let foot = editor.view.textContainerOrigin.y + fragment.layoutFragmentFrame.minY + box.maxY
            #expect(abs(foot - baseline) <= 0.5, "\(task)'s box ends at \(foot), its label's baseline at \(baseline)")
        }
    }

    /// Item 5: a checked box's check is the paper, which reads at 4.5:1 or more on the accent's fill in every theme,
    /// light and dark, with and without Increase Contrast.
    @Test func aCheckedBoxsCheckIsThePaper() throws {
        let text = "- [x] done\n\nEnd\n"
        let editor = Editor(text, caret: text.utf16.count)
        guard case .task(let task)? = editor.role(at: 0) else { Issue.record("no box on the task"); return }
        #expect(task.checked && task.mark == ThemeStore.shared.color(.paper) && task.check == ThemeStore.shared.color(.signal))
        for theme in Theme.all {
            let variants = [("light", theme.lightColors), ("dark", theme.darkColors), ("light increased", theme.increasedLightColors), ("dark increased", theme.increasedDarkColors)]
            for (variant, colors) in variants {
                let (paper, signal) = (try #require(colors[.paper].flatMap(OKLCH.init)), try #require(colors[.signal].flatMap(OKLCH.init)))
                #expect(paper.contrast(with: signal) >= 4.5, "\(theme.name) \(variant): \(paper.contrast(with: signal))")
            }
        }
    }

    /// T10: a wrapped head's cells hang from its row's top, as body cells do, though they set in different counts of
    /// lines, and an unwrapped head's text stands as far above its rule as the spec measures.
    @Test func aWrappedHeadsCellsHangFromTheRowTop() throws {
        let editor = Editor(Self.backoff, caret: 0, width: 900)
        let view = editor.view
        let head = try #require(editor.fragment(at: editor.find("| Endpoint").location) as? BlockFragment)
        guard case .table(let rule) = head.line.role, rule.cells.count == 5 else { Issue.record("the wide head does not wrap at 900"); return }
        let heights = rule.cells.map { $0.text.boundingRect(with: NSSize(width: $0.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height }
        #expect(Set(heights).count > 1 && rule.cells.allSatisfy { $0.top == 0 }, "head cells \(heights) pt tall, \(rule.cells.map(\.top)) below the row's top")
        func ruleY(_ fragment: BlockFragment) throws -> CGFloat {
            view.textContainerOrigin.y + fragment.layoutFragmentFrame.minY + fragment.lineTop
                + (try #require(fragment.textLineFragments.first).typographicBounds.height / 2).rounded()
        }
        let plainDelimiter = try #require(editor.fragment(at: editor.find("|--:|").location) as? BlockFragment)
        let baseline = try #require(view.baseline(at: editor.find("Attempt").location))
        if Self.defaults { #expect(abs(try ruleY(plainDelimiter) - baseline - 10.8) <= 0.5) }
    }

    /// T11: a table that fit when the caret came in keeps one-line rows while typing widens it past the container, and
    /// wraps once the caret leaves.
    @Test func aTableKeepsItsFitUntilTheCaretLeaves() {
        let editor = Editor("Intro\n\n| a | b |\n|---|---|\n| c | d |\n\nAfter\n", caret: 0, width: 500)
        let view = editor.view
        func drawn() -> [Bool] {
            ["| a", "| c"].map { row in
                if case .table(let rule)? = editor.role(at: editor.find(row).location) { !rule.cells.isEmpty } else { true }
            }
        }
        #expect(drawn() == [false, false])
        editor.place(NSMaxRange(editor.find("| c")))
        for _ in 0..<12 {
            editor.edit { view.insertText(" wide words", replacementRange: view.selectedRange()) }
            #expect(drawn() == [false, false])
        }
        guard case .table(let rule)? = editor.role(at: editor.find("| a").location) else { Issue.record("no rule on the head"); return }
        #expect(rule.width > view.textContainer!.size.width)
        editor.place(0)
        #expect(drawn() == [true, true])
    }

    /// T7: in a table too wide for a 900 pt window, the caret's cell is text wrapping in its own column while a sentence
    /// is typed into it. No other cell of its row or above moves, nor the row's top; the rows under it move
    /// down only by what the cell's lines pass the row's height, once it outgrows its tallest neighbor. Find shows a word
    /// it finds in the cell.
    @Test func theCaretsCellInAWrappedTableIsTextInItsColumn() throws {
        let note = Self.backoff + "\nAfter the table.\n"
        let editor = Editor(note, caret: (note as NSString).range(of: "The table below").location, width: 900, height: 900)
        let view = editor.view
        let line = ThemeStore.shared.bodyLineHeight
        var rows: [Int] { ["| Endpoint", "| `POST /v1/events`", "| `POST /v1/batch`"].map { editor.find($0).location } }
        func drawn() throws -> [String: (row: Int, box: NSRect)] { try editor.drawnCells(rows) }
        let cell = "retry with backoff, record the status code and the first 200 bytes of the body"
        let before = try drawn()
        try #require(before.count == 15, "the wide table draws \(before.count) cells at 900")
        let column = try #require(before[cell]).box
        let drawnRow = try #require(editor.fragment(at: rows[1]) as? BlockFragment)
        let (top, height) = (try editor.lineBox(at: rows[1]).minY, drawnRow.layoutFragmentFrame.height - drawnRow.lineTop)
        let after = try editor.lineBox(at: editor.find("After the table.").location).minY
        editor.place(NSMaxRange(editor.find(cell)))
        let added = " then retry the whole request once more, and when that fails as well, park the event and page the platform on-call."
        for typed in 0...added.count {
            if typed > 0 {
                editor.edit { view.insertText(String(Array(added)[typed - 1]), replacementRange: view.selectedRange()) }
            }
            let now = try drawn()
            let row = try #require(editor.fragment(at: rows[1]) as? BlockFragment)
            let grown = max(CGFloat(row.textLineFragments.count) * line - height, 0)
            if typed == 0 { #expect(grown == 0, "the cell's text sets \(row.textLineFragments.count) lines in a \(height) pt row") }
            #expect(Set(now.keys) == Set(before.keys).subtracting([cell]), "drawn \(now.keys.sorted())")
            for (text, (index, box)) in now {
                let old = try #require(before[text]).box
                let down = index > 1 ? grown : 0
                #expect(
                    abs(box.minX - old.minX) <= 0.5 && abs(box.minY - old.minY - down) <= 0.5 && abs(box.width - old.width) <= 0.5,
                    "\(text) at \(box), drawn at \(old), \(typed) characters typed")
            }
            #expect(abs(try editor.lineBox(at: rows[1]).minY - top) <= 0.5, "the row's top, \(typed) characters typed")
            let moved = try editor.lineBox(at: editor.find("After the table.").location).minY
            #expect(abs(moved - after - grown) <= 0.5, "the text after the table at \(moved), \(after) before, \(typed) characters typed")
        }
        // The cell wraps in its column, on lines a line apart, its first glyph at the column's start.
        let typed = editor.find(cell + added)
        try #require(typed.location != NSNotFound)
        let start = try editor.glyphX(at: typed.location)
        #expect(abs(start - column.minX) <= 0.5, "the cell's text starts at \(start), its column at \(column.minX)")
        let text = view.string as NSString
        for at in typed.location..<NSMaxRange(typed) where text.character(at: at) != 0x20 {
            let glyph = editor.frame(NSRange(location: at, length: 1))
            #expect(glyph.minX >= column.minX - 0.5 && glyph.maxX <= column.maxX + 0.5, "\(text.substring(with: NSRange(location: at, length: 1))) at \(glyph), the column \(column)")
        }
        let row = try #require(editor.fragment(at: rows[1]) as? BlockFragment)
        let tops = row.textLineFragments.map(\.typographicBounds.minY)
        #expect(tops.count > Int(height / line) && zip(tops, tops.dropFirst()).allSatisfy { abs($1 - $0 - line) <= 0.5 }, "lines at \(tops)")
        // Find selects a word in it, where it shows.
        let pasteboard = NSPasteboard(name: .find)
        let saved = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }
        func find(_ action: NSTextFinder.Action) {
            let item = NSMenuItem()
            item.tag = action.rawValue
            view.performFindPanelAction(item)
        }
        let word = editor.find("status")
        view.setSelectedRange(word)
        find(.setSearchString)
        editor.place(NSMaxRange(typed))
        find(.nextMatch)
        #expect(view.selectedRange() == word)
        let found = editor.frame(word)
        let bottom = top + CGFloat(tops.count) * line
        #expect(
            found.width > 10 && found.minX >= column.minX - 0.5 && found.maxX <= column.maxX + 0.5 && found.minY >= top - 0.5 && found.maxY <= bottom + 0.5,
            "found at \(found), the cell in \(column.minX)...\(column.maxX) and \(top)...\(bottom)")
    }

    /// T7 in aligned columns: typing in the caret's cell of a wrapped table's centered column, then of its numeric
    /// column, which aligns right, moves no other drawn cell by more than 0.5 pt.
    @Test func typingInAnAlignedCaretsCellMovesNoOtherCell() throws {
        let note = """
            | Endpoint | Tries | Mode | Behavior on 5xx | Escalation when the subscriber stays down for more than an hour |
            |---|---|:-:|---|---|
            | `POST /v1/events` | 17 | backoff | retry with backoff, record the status code and the first 200 bytes of the body | page platform on-call, then email the subscriber's listed contact |
            | `POST /v1/batch` | 3 | split | split the batch in half and retry each half | open a ticket in the ingest queue |

            After the table.

            """
        let editor = Editor(note, caret: (note as NSString).range(of: "After").location, width: 900, height: 900)
        let view = editor.view
        var rows: [Int] { ["| Endpoint", "| `POST /v1/events`", "| `POST /v1/batch`"].map { editor.find($0).location } }
        for (cell, added) in [("backoff", " now"), ("17", "45")] {
            editor.place(editor.find("After").location)
            let before = try editor.drawnCells(rows)
            try #require(before.count == 15, "the wide table draws \(before.count) cells at 900")
            editor.place(NSMaxRange(editor.find(cell)))
            for typed in 0...added.count {
                if typed > 0 {
                    editor.edit { view.insertText(String(Array(added)[typed - 1]), replacementRange: view.selectedRange()) }
                }
                let now = try editor.drawnCells(rows)
                #expect(Set(now.keys) == Set(before.keys).subtracting([cell]), "drawn \(now.keys.sorted())")
                for (text, (_, box)) in now {
                    let old = try #require(before[text]).box
                    #expect(
                        abs(box.minX - old.minX) <= 0.5 && abs(box.minY - old.minY) <= 0.5 && abs(box.width - old.width) <= 0.5,
                        "\(text) at \(box), drawn at \(old), \(typed) characters typed in \(cell)")
                }
            }
        }
    }

    /// Item 1: the wide table at 1440, then at 900 through the column's fit: the long head in 4 lines or fewer and no
    /// taller than the body rows, row 1 in fewer lines than round 4's 7 and the body than its 12, the body no taller than
    /// with its head held to any of 2 to 4 lines and the head no taller on a tie, "Endpoint" hanging from the head's top,
    /// every drawn cell inside the container and the bleed left of the text edge, and with the caret in row 1, column 3 as
    /// the window narrows, every column where the fit without the caret puts it. The drawn "10 s" keeps its number and
    /// unit together. At 660, the editor's width beside the sidebar in a 900 pt window, the head holds to 4 lines.
    @Test func aWideTableFitsAgainWhenTheWindowNarrows() throws {
        let note = Self.backoff + "\nAfter the table.\n"
        let editor = Editor(note, caret: (note as NSString).range(of: "After the table.").location, width: 1440, height: 900)
        var rows: [Int] { ["| Endpoint", "| `POST /v1/events`", "| `POST /v1/batch`"].map { editor.find($0).location } }
        let cell = "retry with backoff, record the status code and the first 200 bytes of the body"
        func resize(_ width: CGFloat) { editor.window.setContentSize(NSSize(width: width, height: 900)) }
        let wide = try editor.drawnCells(rows)
        let (widths, lines) = try editor.wideTable()
        print("TableTests: the wide table at 1440 has columns \(widths) pt wide and rows of \(lines) lines")
        resize(900)
        let fit = try editor.drawnCells(rows)
        try #require(fit.count == 15, "the wide table draws \(fit.count) cells at 900")
        #expect(fit.contains { $0.value.box.width != wide[$0.key]?.box.width }, "the columns keep their 1440 widths")
        // The long head holds to `lines` lines, and its row is no taller than the table's tallest body row.
        func headHolds(_ editor: Editor, at width: CGFloat, lines: CGFloat) throws {
            let line = ThemeStore.shared.bodyLineHeight
            let rows = ["| Endpoint", "| `POST /v1/events`", "| `POST /v1/batch`"].map { editor.find($0).location }
            let fragments = try rows.map { try #require(editor.fragment(at: $0) as? BlockFragment) }
            guard case .table(let head) = fragments[0].line.role, let escalation = head.cells.last else { Issue.record("the wide head does not wrap at \(width)"); return }
            let tall = escalation.text.boundingRect(with: NSSize(width: escalation.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height
            #expect(tall <= lines * line + 0.5, "the head sets \(tall / line) lines in a \(escalation.width) pt column at \(width)")
            let heights = try fragments.map { try #require($0.textLineFragments.first).typographicBounds.height }
            #expect(heights[0] <= (heights.dropFirst().max() ?? 0) + 0.5, "the head row \(heights[0]) pt, the body rows \(heights.dropFirst()) at \(width)")
            let (widths, counts) = try editor.wideTable()
            print("TableTests: the wide table at \(width) has columns \(widths) pt wide and rows of \(counts) lines")
        }
        try headHolds(editor, at: 900, lines: 4)
        let counts = try editor.wideTable().lines
        #expect(counts.count == 3 && counts[1] < 7 && counts.dropFirst().reduce(0, +) < 12, "rows of \(counts) lines at 900")
        // The body is no taller than with its head held to 2, 3 or 4 lines, and on a tie the head is no taller.
        func heights() throws -> (body: CGFloat, head: CGFloat) {
            let tall = try rows.map { try #require(editor.fragment(at: $0).textLineFragments.first).typographicBounds.height }
            return (tall.dropFirst().reduce(0, +), tall[0])
        }
        let tables = editor.view.styler.tables
        let shortest = try heights()
        let held = try (2...4).map { cap in
            tables.heads = cap...cap
            for range in tables.ranges { editor.view.styler.restyleNow(range) }
            return try heights()
        }
        tables.heads = 2...4
        for range in tables.ranges { editor.view.styler.restyleNow(range) }
        let restored = try heights()
        #expect(
            held.allSatisfy { shortest.body <= $0.body + 0.5 && (shortest.body < $0.body - 0.5 || shortest.head <= $0.head + 0.5) }
                && abs(restored.body - shortest.body) <= 0.5 && abs(restored.head - shortest.head) <= 0.5,
            "the body \(shortest.body) pt and the head \(shortest.head) at 900, \(held) with the head held to 2, 3 and 4 lines")
        print("TableTests: the wide table at 900 has a \(shortest.body) pt body and a \(shortest.head) pt head, \(held.map { [$0.body, $0.head] }) with its head held to 2, 3 and 4 lines")
        let head = try #require(editor.fragment(at: rows[0]) as? BlockFragment)
        let top = editor.view.textContainerOrigin.y + head.layoutFragmentFrame.minY + head.lineTop
        let endpoint = try #require(fit["Endpoint"]).box
        #expect(abs(endpoint.minY - top) <= 0.5, "Endpoint's top at \(endpoint.minY), the head's at \(top)")
        let container = try #require(editor.view.textContainer)
        let (left, right) = (editor.edge - tables.bleed, editor.view.textContainerOrigin.x + container.size.width - container.lineFragmentPadding)
        for (text, (_, box)) in fit {
            #expect(box.minX >= left - 0.5 && box.maxX <= right + 0.5, "\(text) at \(box), the table's room \(left)...\(right)")
        }
        #expect(fit["retry with backoff after a 10\u{00A0}s connect timeout"] != nil, "drawn \(fit.keys.sorted())")
        resize(1440)
        editor.place(editor.find(cell).location)
        resize(900)
        let careted = try editor.drawnCells(rows)
        #expect(Set(careted.keys) == Set(fit.keys).subtracting([cell]), "drawn \(careted.keys.sorted())")
        for (text, (_, box)) in careted {
            let old = try #require(fit[text]).box
            #expect(abs(box.minX - old.minX) <= 0.5 && abs(box.width - old.width) <= 0.5, "\(text) at \(box), \(old) with the caret elsewhere")
        }
        let column = try #require(fit[cell]).box
        #expect(abs(try editor.glyphX(at: editor.find(cell).location) - column.minX) <= 0.5)
        // At 660, the editor's width beside the sidebar in a 900 pt window, where the shortest table takes a 4-line head.
        try headHolds(Editor(note, caret: (note as NSString).range(of: "After the table.").location, width: 660, height: 900), at: 660, lines: 4)
    }

    /// Item 1: a short code span in the wide table's first column keeps one line where the body sets as short with it:
    /// at 1440, and at 1200, the editor's width beside the sidebar in a 1440 pt window, where round 4 broke it.
    @Test func aWideTablesShortCodeKeepsOneLineWhenTheBodyAllows() throws {
        let note = Self.backoff + "\nAfter the table.\n"
        let line = ThemeStore.shared.bodyLineHeight
        for width: CGFloat in [1440, 1200] {
            let editor = Editor(note, caret: (note as NSString).range(of: "After the table.").location, width: width, height: 900)
            let (widths, lines) = try editor.wideTable()
            print("TableTests: the wide table at \(width) has columns \(widths) pt wide and rows of \(lines) lines")
            for code in ["POST /v1/events", "POST /v1/batch"] {
                guard case .table(let rule)? = editor.role(at: editor.find("| `\(code)`").location), let cell = rule.cells.first else {
                    Issue.record("the wide table does not wrap at \(width)")
                    return
                }
                let height = cell.text.boundingRect(with: NSSize(width: cell.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height
                #expect(height < 1.5 * line, "\(code) sets \(height / line) lines in a \(cell.width) pt column at \(width)")
            }
        }
    }

    /// The README's comparison table.
    static let readme = """
        | | Obsidian | Notion | Dewline |
        |---|---|---|---|
        | Markdown with syntax hidden until the caret arrives | Yes | n/a | Yes |
        | Open an existing vault or folder in place, no import | Yes | No | Yes |
        | Wikilinks, embeds, #tags, callouts, front matter | Yes | Partial | Yes |
        | Backlinks pane, graph view, Canvas, Bases | Yes | n/a | Backlinks pane only |
        | Community plugins and themes | 2,000+ | Integrations | No, by design (four built-in themes) |
        | Phone and tablet apps | Yes | Yes | No (edit the files in iA Writer or Working Copy) |
        | Sync between your devices | Paid Sync | Cloud | Through iCloud Drive or git, device test pending ([how](https://dewline.arkwerx.com/docs/sync/)) |
        | Databases, views, relations | Bases | Yes | No |
        | Web access, public pages | Publish (paid) | Yes | No |
        | Team workspace, permissions | No | Yes | No |
        | Live co-editing | Plugins | Yes | No (off for now) |
        | Works offline, files on disk | Yes | Limited | Yes |
        | Export HTML, PDF, DOCX | PDF, plugins | Yes, with losses | Yes |
        | Native Mac app | No (Electron) | No (Electron) | Yes (AppKit, TextKit 2) |

        """

    /// Item 2: the README table's short cells keep one line, whether the table fits or wraps, at 1440 it wraps from the
    /// text edge in the room right of it, and a long head wraps in its own column, which is no wider than its widest body
    /// cell or a third of the head.
    @Test func shortCellsKeepOneLineAndALongHeadWrapsInItsColumn() throws {
        let line = ThemeStore.shared.bodyLineHeight
        for width: CGFloat in [1440, 900] {
            let note = Self.readme + "\nAfter\n"
            let editor = Editor(note, caret: (note as NSString).range(of: "After").location, width: width, height: 900)
            if width == 900 {
                guard case .table(let rule)? = editor.role(at: editor.find("| Web access").location), !rule.cells.isEmpty else {
                    Issue.record("the README table does not wrap at 900")
                    continue
                }
            } else {
                let fragment = try #require(editor.fragment(at: editor.find("| Web access").location) as? BlockFragment)
                let container = try #require(editor.view.textContainer)
                guard case .table(let rule) = fragment.line.role else { Issue.record("no rule on the README table"); continue }
                let left = editor.view.textContainerOrigin.x + fragment.layoutFragmentFrame.minX + fragment.tableStart
                #expect(
                    abs(left - editor.edge) <= 0.5 && rule.width <= container.size.width - 2 * container.lineFragmentPadding + 0.5,
                    "the README table from \(left), \(rule.width) wide, the text edge at \(editor.edge)")
            }
            for short in ["Publish (paid)", "Yes, with losses", "No (Electron)"] {
                let at = editor.find(short).location
                if case .table(let rule)? = editor.role(at: at), !rule.cells.isEmpty {
                    for drawn in rule.cells where drawn.text.string == short {
                        let height = drawn.text.boundingRect(with: NSSize(width: drawn.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height
                        #expect(height < 1.5 * line, "\(short) sets \(height) pt in a \(drawn.width) pt column at \(width)")
                    }
                } else {
                    let first = editor.rect(NSRange(location: at, length: 1)), last = editor.rect(NSRange(location: at + short.utf16.count - 1, length: 1))
                    #expect(abs(first.minY - last.minY) < 1, "\(short) at \(width)")
                }
            }
        }
        let editor = Editor(Self.backoff, caret: 0, width: 1440, height: 900)
        let cells = try ["| Endpoint", "| `POST /v1/events`", "| `POST /v1/batch`"].map { row -> [TableCell] in
            guard case .table(let rule) = try #require(editor.fragment(at: editor.find(row).location) as? BlockFragment).line.role else { return [] }
            return rule.cells
        }
        try #require(cells.allSatisfy { $0.count == 5 }, "the wide table does not wrap at 1440")
        let head = cells[0][4]
        let widest = cells.dropFirst().map { $0[4].text.size().width }.max() ?? 0
        let natural = head.text.size().width
        #expect(head.width <= max(widest, natural / 3).rounded(.up) + 0.5, "column 5 is \(head.width) wide, its widest body cell \(widest), its head \(natural)")
        let height = head.text.boundingRect(with: NSSize(width: head.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height
        #expect(height > 1.5 * line, "the head sets \(height) pt")
    }

    /// Item 4: a wrapped row's hidden source carries no code chip, with the caret elsewhere and in its row, so no chip is
    /// shorter than code is tall.
    @Test func aWrappedRowsHiddenSourceDrawsNoChip() throws {
        let note = Self.backoff + "\nAfter the table.\n"
        let editor = Editor(note, caret: (note as NSString).range(of: "After the table.").location, width: 900, height: 900)
        let view = editor.view
        let storage = try #require(view.textStorage)
        let table = try #require(view.styler.tables.range(at: editor.find("| Endpoint").location))
        guard case .table(let rule)? = editor.role(at: editor.find("| `POST /v1/events`").location), let first = rule.cells.first else {
            Issue.record("the wide table does not wrap at 900")
            return
        }
        let code = try #require(first.text.attribute(.font, at: 1, effectiveRange: nil) as? NSFont)
        for caret in [NSMaxRange(table) + 1, editor.find("retry with backoff, record").location] {
            editor.place(caret)
            storage.enumerateAttribute(.font, in: table) { value, run, _ in
                guard (value as? NSFont)?.pointSize ?? 1 < 1 else { return }
                storage.enumerateAttribute(.dewlineCodeChip, in: run) { chip, part, _ in
                    #expect(chip == nil, "a code chip on the hidden \(part)")
                }
            }
            for chip in view.codeChips(in: table) {
                #expect(chip.rect.height >= code.ascender - code.descender, "a chip \(chip.rect) shorter than \(code)")
            }
        }
    }

    /// Item 3: a code span in a drawn cell breaks only at its blanks: in the wide table at 660, the editor's width beside
    /// the sidebar in a 900 pt window, each code span of column 1 sets its method on one line and its path whole on the
    /// next, in a column at least as wide as the path and the kern of the hidden backtick after it, on one chip a line
    /// with 3 pt corners that ends a chip's pad past the line's last glyph that shows, so no chip runs over the blank at
    /// the break.
    @Test func aCodeSpanInACellBreaksOnlyAtItsBlanks() throws {
        let note = Self.backoff + "\nAfter the table.\n"
        let editor = Editor(note, caret: (note as NSString).range(of: "After the table.").location, width: 660, height: 900)
        for code in ["POST /v1/events", "POST /v1/batch"] {
            guard case .table(let rule)? = editor.role(at: editor.find("| `\(code)`").location), let cell = rule.cells.first else {
                Issue.record("the wide table does not wrap at 660")
                return
            }
            let box = CGPath(rect: CGRect(x: 0, y: 0, width: cell.width, height: 1000), transform: nil)
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(cell.text), CFRange(), box, nil)
            let text = cell.text.string as NSString
            // Each line's text but the hidden backticks and the characters that take no room.
            let lines = (CTFrameGetLines(frame) as! [CTLine]).map { line in
                let range = CTLineGetStringRange(line)
                let scalars = text.substring(with: NSRange(location: range.location, length: range.length)).unicodeScalars
                return String(String.UnicodeScalarView(scalars.filter { $0 != "`" && !$0.properties.isDefaultIgnorableCodePoint }))
            }
            #expect(lines.count > 1 && lines.dropLast().allSatisfy { $0.hasSuffix(" ") } && lines[1].hasPrefix("/"), "\(code) sets as \(lines) in \(cell.width) pt")
            let slash = text.range(of: "/").location
            let font = try #require(cell.text.attribute(.font, at: slash, effectiveRange: nil) as? NSFont)
            let kern = cell.text.attribute(.kern, at: cell.text.length - 1, effectiveRange: nil) as? CGFloat ?? 0
            let part = String(code.drop { $0 != "/" })
            let width = NSAttributedString(string: part, attributes: [.font: font]).size().width
            #expect(cell.width >= width + kern, "column 1 is \(cell.width) wide, \(part) \(width) and its backtick's kern \(kern)")
            let typeset = CTFrameGetLines(frame) as! [CTLine]
            var origins = [CGPoint](repeating: .zero, count: typeset.count)
            CTFrameGetLineOrigins(frame, CFRange(), &origins)
            let chips = cell.chips.sorted { $0.boundingBox.minY < $1.boundingBox.minY }
            #expect(chips.count == typeset.count, "\(code) draws \(chips.count) chips on \(typeset.count) lines")
            for (line, (origin, chip)) in zip(typeset, zip(origins, chips)) {
                let range = CTLineGetStringRange(line)
                let shown = try #require((range.location..<range.location + range.length).last { at in
                    let character = text.character(at: at)
                    return character != 0x60 && character != 0x20 && !(Unicode.Scalar(character)?.properties.isDefaultIgnorableCodePoint ?? false)
                })
                let end = origin.x + CTLineGetOffsetForStringIndex(line, shown + 1, nil)
                let box = chip.boundingBox
                #expect(
                    abs(box.maxX - end - MarkdownStyler.chipPad) <= 0.5 && chip == CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil),
                    "\(code)'s chip \(box) on a line whose last glyph ends at \(end)")
            }
        }
    }

    /// Item 4: a table that fits right of the text edge starts there, on one line a row; a wider one whose least widths
    /// fit there wraps and starts there too; one whose least widths do not fit wraps from the pane margin, the bleed left
    /// of the text edge, to the container's right edge; a table that fits the column stays flush.
    @Test func wideTablesHangFromTheTextEdgeOrThePaneMargin() throws {
        func table(_ columns: ClosedRange<Int>, cell: (Int) -> String = { "cell \($0)" }) -> String {
            "| " + columns.map { "column \($0)" }.joined(separator: " | ") + " |\n|" + String(repeating: "---|", count: columns.count)
                + "\n| " + columns.map(cell).joined(separator: " | ") + " |\n"
        }
        let long = table(21...24) { "cell \($0) " + String(repeating: "of many words ", count: 8) }
        let note = "Intro\n\n\(table(1...7))\n\(long)\n\(table(11...20))\n| a | b |\n|---|---|\n| c | d |\n\nAfter\n"
        let editor = Editor(note, caret: 0, width: 1200)
        let view = editor.view
        let container = try #require(view.textContainer)
        let bleed = view.styler.tables.bleed
        let (start, end) = (editor.edge, editor.edge + container.column - 2 * container.lineFragmentPadding)
        let room = container.size.width - 2 * container.lineFragmentPadding
        func table(_ row: String) throws -> (left: CGFloat, width: CGFloat, wraps: Bool) {
            let fragment = try #require(editor.fragment(at: editor.find(row).location) as? BlockFragment)
            guard case .table(let rule) = fragment.line.role else { throw CocoaError(.featureUnsupported) }
            return (view.textContainerOrigin.x + fragment.layoutFragmentFrame.minX + fragment.tableStart, rule.width, !rule.cells.isEmpty)
        }
        let wide = try table("| cell 1 ")
        #expect(!wide.wraps && wide.width > end - start && wide.width <= room, "the table \(wide.width) wide, the column \(end - start), the room \(room)")
        #expect(abs(wide.left - start) <= 0.5, "the table from \(wide.left), the text edge at \(start)")
        let wrapped = try table("| cell 21 ")
        #expect(wrapped.wraps && wrapped.width <= room + 0.5, "the table \(wrapped.width) wide, the room \(room)")
        #expect(abs(wrapped.left - start) <= 0.5, "the table from \(wrapped.left), the text edge at \(start)")
        let broad = try table("| cell 11 ")
        #expect(broad.wraps && bleed > 0, "the table wraps: \(broad.wraps), the bleed \(bleed)")
        #expect(
            abs(start - broad.left - bleed) <= 0.5 && abs(broad.left + broad.width - (start + room)) <= 0.5,
            "the table from \(broad.left), \(broad.width) wide, the text edge at \(start), the bleed \(bleed), the room \(room)")
        #expect(abs(try table("| c |").left - start) <= 0.5)
    }

    @Test func tabAndShiftTabMoveBetweenCellsPastTheDelimiterRow() {
        let editor = Editor(Self.text, caret: 0)
        editor.place(editor.find("Name").location + 1)
        let body = editor.find("| apple").location
        for (cell, from) in [("Qty", 0), ("Note", 0), ("apple", 0), ("3", body), ("ok", body), ("kiwi fruit", 0)] {
            editor.view.insertTab(nil)
            #expect(editor.view.selectedRange() == editor.find(cell, from: from), "Tab to \(cell)")
        }
        editor.view.insertBacktab(nil)
        #expect(editor.view.selectedRange() == editor.find("ok"))
        editor.place(editor.find("Name").location)
        editor.view.insertBacktab(nil)
        #expect(editor.view.selectedRange() == editor.find("Name"))
        #expect(editor.view.string == Self.text)
    }

    /// The table after Tab in its last cell, aligned, with the alignments kept.
    static let added = """
        Intro

        | Name       | Qty | Note     |
        | :--------- | --: | :------: |
        | apple      | 3   | ok       |
        | kiwi fruit | 12  | fine one |
        |            |     |          |

        After

        """

    @Test func tabInTheLastCellAddsAnAlignedRow() {
        let editor = Editor(Self.text, caret: 0)
        editor.place(editor.find("fine").location)
        editor.edit { editor.view.insertTab(nil) }
        #expect(editor.view.string == Self.added)
        #expect(editor.view.selectedRange() == NSRange(location: editor.find("|            |").location + 2, length: 0))
        editor.edit { editor.view.insertText("pear", replacementRange: editor.view.selectedRange()) }
        editor.view.insertTab(nil)
        #expect(editor.view.selectedRange() == NSRange(location: editor.find("pear").location + 17, length: 0))
        editor.view.styler.undoManager.undo()
        editor.view.styler.undoManager.undo()
        #expect(editor.view.string == Self.text)
    }

    @Test func insertRowsAndColumnsAndSelectTheNewCell() throws {
        func run(_ command: TableEditing, at cell: String, from: Int = 0) -> Editor {
            let editor = Editor("| a | b |\n|---|--:|\n| c | d |\n", caret: 0)
            editor.place(editor.find(cell, from: from).location)
            let item = NSMenuItem(title: command.name, action: #selector(EditorTextView.editTableItem(_:)), keyEquivalent: "")
            item.tag = command.rawValue
            #expect(editor.view.validateMenuItem(item))
            editor.edit { editor.view.editTableItem(item) }
            return editor
        }
        let below = run(.rowBelow, at: "a")
        #expect(below.view.string == "| a   | b   |\n| --- | --: |\n|     |     |\n| c   | d   |\n")
        #expect(below.view.selectedRange() == NSRange(location: 30, length: 0))
        let above = run(.rowAbove, at: "c")
        #expect(above.view.string == "| a   | b   |\n| --- | --: |\n|     |     |\n| c   | d   |\n")
        #expect(above.view.selectedRange() == NSRange(location: 30, length: 0))
        #expect(run(.rowAbove, at: "a").view.string == "| a | b |\n|---|--:|\n| c | d |\n")
        let left = run(.columnLeft, at: "d")
        #expect(left.view.string == "| a   |     | b   |\n| --- | --- | --: |\n| c   |     | d   |\n")
        #expect(left.view.selectedRange() == NSRange(location: 48, length: 0))
        let right = run(.columnRight, at: "d")
        #expect(right.view.string == "| a   | b   |     |\n| --- | --: | --- |\n| c   | d   |     |\n")
        #expect(right.view.selectedRange() == NSRange(location: 54, length: 0))
        right.view.styler.undoManager.undo()
        #expect(right.view.string == "| a | b |\n|---|--:|\n| c | d |\n")
        let crlf = Editor("| a | b |\r\n|---|---|\r\n| c | d |\r\n", caret: 0)
        crlf.view.insertBacktab(nil)
        #expect(crlf.view.selectedRange() == crlf.find("a"))
        crlf.place(crlf.find("| c").location)
        crlf.view.insertBacktab(nil)
        #expect(crlf.view.selectedRange() == crlf.find("b"))
        crlf.place(crlf.find("d").location)
        crlf.view.insertTab(nil)
        #expect(crlf.view.string == "| a   | b   |\r\n| --- | --- |\r\n| c   | d   |\r\n|     |     |\r\n")
        // Lines selected across rows take Tab as before, with no cell to move to.
        let rest = (crlf.view.string as NSString).substring(from: 20)
        crlf.view.setSelectedRange(NSRange(location: 0, length: 20))
        crlf.view.insertTab(nil)
        #expect(crlf.view.string == "\t" + rest)
        let outside = Editor("Prose\n\n| a |\n|---|\n", caret: 2)
        let item = NSMenuItem(title: "", action: #selector(EditorTextView.editTableItem(_:)), keyEquivalent: "")
        item.tag = TableEditing.rowBelow.rawValue
        #expect(!outside.view.validateMenuItem(item))
    }
}

@MainActor
struct TaskBoxTests {
    static let text = "- [ ] Buy milk\n- [x] Done\n\nEnd\n"

    @Test func aClickTogglesOneByteAndUndoRestoresIt() throws {
        let editor = Editor(Self.text, caret: Self.text.utf16.count)
        let view = editor.view
        guard case .task(let task)? = editor.role(at: 0) else { Issue.record("no box"); return }
        #expect(!task.checked && task.label == "Buy milk" && task.at == 2)
        // The box sits over its `[ ]`.
        let chars = view.convert(editor.window.convertFromScreen(editor.rect(NSRange(location: 2, length: 3))), from: nil)
        #expect(view.taskBox(at: NSPoint(x: chars.midX, y: chars.midY)) == 3)
        #expect(view.taskBox(at: NSPoint(x: chars.maxX + 40, y: chars.midY)) == nil)
        let caret = view.selectedRange()
        let point = view.convert(NSPoint(x: chars.midX, y: chars.midY), to: nil)
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: editor.window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        editor.edit { view.mouseDown(with: click) }
        let before = Array(Self.text.utf8), after = Array(view.string.utf8)
        #expect(after.count == before.count)
        #expect(zip(before, after).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset) == [3])
        #expect(view.string.hasPrefix("- [x] Buy milk"))
        #expect(view.selectedRange() == caret)
        guard case .task(let checked)? = editor.role(at: 0) else { Issue.record("no box after the click"); return }
        #expect(checked.checked)
        view.styler.undoManager.undo()
        #expect(view.string == Self.text)
    }

    @Test func boxesAreCheckboxesToAccessibility() {
        let editor = Editor(Self.text, caret: Self.text.utf16.count)
        let boxes = (editor.view.accessibilityChildren() ?? []).compactMap { $0 as? TaskBoxElement }
        #expect(boxes.map { $0.accessibilityRole() } == [.checkBox, .checkBox])
        #expect(boxes.map { $0.accessibilityLabel() } == ["Buy milk", "Done"])
        #expect(boxes.map { $0.accessibilityValue() as? Int } == [0, 1])
        editor.edit { _ = boxes.first?.accessibilityPerformPress() }
        #expect(editor.view.string == Self.text.replacingOccurrences(of: "- [ ] Buy", with: "- [x] Buy"))
    }

    @Test func theCaretShowsTheBoxsSource() {
        let editor = Editor(Self.text, caret: Self.text.utf16.count)
        #expect(editor.role(at: 0) != nil)
        editor.place(3)
        #expect(editor.role(at: 0) == nil)
        #expect(editor.view.textStorage!.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? NSColor != NSColor.clear)
        editor.place(Self.text.utf16.count)
        #expect(editor.role(at: 0) != nil)
        #expect(editor.view.string == Self.text)
    }
}
