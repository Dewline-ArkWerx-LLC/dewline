import AppKit
import Testing
@testable import Dewline

/// The editor in a window that reports itself key and is never ordered front, as `TextRhythmTests` builds it; every
/// measure comes from its laid-out text, in the view, and an x from the column's text edge.
@MainActor
private struct Lists {
    let window: KeyWindow
    let view: EditorTextView

    init(_ text: String) throws {
        let scrollView = EditorTextView.scrollView()
        window = KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        view = try #require(scrollView.documentView as? EditorTextView)
        view.string = text
        window.makeFirstResponder(view)
        place(text.utf16.count)
    }

    /// Empties the view first: a closed window's text system stays alive for a while, still holding the text.
    func close() {
        view.string = ""
        window.contentView = nil
        window.close()
    }

    func place(_ caret: Int) {
        view.setSelectedRange(NSRange(location: caret, length: 0))
        settle()
    }

    func type(_ text: String) {
        view.insertText(text, replacementRange: view.selectedRange())
        settle()
    }

    func settle() {
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        window.layoutIfNeeded()
        window.displayIfNeeded()
    }

    /// Runs `edit` in its own undo group, as an event would.
    func edit(_ edit: () -> Void) {
        let undo = view.styler.undoManager
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        edit()
        undo.endUndoGrouping()
        settle()
    }

    func at(_ text: String) -> Int {
        (view.string as NSString).range(of: text).location
    }

    var edge: CGFloat {
        view.textContainerOrigin.x + (view.textContainer?.lineFragmentPadding ?? 0)
    }

    /// `firstRect(forCharacterRange:)` in the view.
    func rect(_ range: NSRange) -> NSRect {
        view.convert(window.convertFromScreen(view.firstRect(forCharacterRange: range, actualRange: nil)), from: nil)
    }

    /// Where CoreText sets the glyph of the character at `index`, from the column's text edge. A kern on the character
    /// before it is in that character's advance; the caret's place between the two splits it in half.
    func x(_ index: Int) throws -> CGFloat {
        let (fragment, origin, start) = try fragment(at: index)
        let line = try #require(fragment.textLineFragments.first { NSLocationInRange(index - start, $0.characterRange) })
        let offset = index - start - line.characterRange.location
        for run in CTLineGetGlyphRuns(CTLineCreateWithAttributedString(line.attributedString.attributedSubstring(from: line.characterRange))) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetStringIndices(run, CFRange(), &indices)
            if let glyph = indices.firstIndex(of: offset) { return origin.x + line.typographicBounds.minX + positions[glyph].x - edge }
        }
        throw Unset(index: index)
    }

    /// The layout fragment holding the character at `index`, its origin in the view, and where its paragraph starts.
    private func fragment(at index: Int) throws -> (fragment: NSTextLayoutFragment, origin: CGPoint, start: Int) {
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        let location = try #require(content.location(content.documentRange.location, offsetBy: index))
        layout.ensureLayout(for: NSTextRange(location: location))
        let fragment = try #require(layout.textLayoutFragment(for: location))
        let frame = fragment.layoutFragmentFrame
        let origin = CGPoint(x: view.textContainerOrigin.x + frame.minX, y: view.textContainerOrigin.y + frame.minY)
        return (fragment, origin, content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location))
    }

    /// Each line the paragraph holding `index` lays out: its characters, and its box in the view.
    func lines(of index: Int) throws -> [(range: NSRange, box: NSRect)] {
        let (fragment, origin, start) = try fragment(at: index)
        return fragment.textLineFragments.map { line in
            (NSRange(location: start + line.characterRange.location, length: line.characterRange.length), line.typographicBounds.offsetBy(dx: origin.x, dy: origin.y))
        }
    }

    /// Where the first character of `range` past its blanks starts, from the column's text edge.
    func textX(_ range: NSRange) throws -> CGFloat {
        let text = view.string as NSString
        var at = range.location
        while at < NSMaxRange(range), [0x20, 0x09].contains(text.character(at: at)) { at += 1 }
        return try x(at)
    }

    /// What the layout fragment holding `index` draws left of `limit` in the view, drawn at 4 pixels a point: the
    /// center of its coverage, the box of its pixels at least half covered, and how much of that box it covers.
    func ink(at index: Int, leftOf limit: CGFloat) throws -> (center: CGPoint, box: CGRect, fill: CGFloat) {
        let (fragment, origin, _) = try fragment(at: index)
        let scale: CGFloat = 4
        let width = Int(ceil(fragment.layoutFragmentFrame.width * scale)) + 1
        let height = Int(ceil(fragment.layoutFragmentFrame.height * scale)) + 1
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        fragment.draw(at: .zero, in: context)
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let columns = min(width, Int(((limit - origin.x) * scale).rounded(.down)))
        func alpha(_ x: Int, _ y: Int) -> CGFloat {
            CGFloat(pixels[(y * width + x) * 4 + 3]) / 255
        }
        var (sum, sumX, sumY, box) = (CGFloat(0), CGFloat(0), CGFloat(0), CGRect.null)
        for y in 0..<height {
            for x in 0..<max(columns, 0) where alpha(x, y) > 0 {
                sum += alpha(x, y)
                (sumX, sumY) = (sumX + alpha(x, y) * (CGFloat(x) + 0.5), sumY + alpha(x, y) * (CGFloat(y) + 0.5))
                if alpha(x, y) >= 0.5 { box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) }
            }
        }
        try #require(sum > 0 && !box.isNull, "nothing drawn left of \(limit)")
        var covered: CGFloat = 0
        for y in Int(box.minY)..<Int(box.maxY) {
            for x in Int(box.minX)..<Int(box.maxX) { covered += alpha(x, y) }
        }
        return (
            CGPoint(x: origin.x + sumX / sum / scale, y: origin.y + sumY / sum / scale),
            CGRect(x: origin.x + box.minX / scale, y: origin.y + box.minY / scale, width: box.width / scale, height: box.height / scale),
            covered / (box.width * box.height)
        )
    }

    /// A press and release at `point` in the view, which the text view tracks. The press is the app's current event
    /// while it does, as a click is when the caret-stop rule reads it.
    func click(at point: NSPoint) throws {
        let location = view.convert(point, to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
        }
        NSApp.postEvent(try event(.leftMouseDown), atStart: true)
        let press = try #require(NSApp.nextEvent(matching: .leftMouseDown, until: .distantPast, inMode: .default, dequeue: true))
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        view.mouseDown(with: press)
        // The release it tracked stays the app's current event, which a later test's caret-stop rule would take for a click.
        NSApp.postEvent(try #require(NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
        )), atStart: true)
        _ = NSApp.nextEvent(matching: .applicationDefined, until: .distantPast, inMode: .default, dequeue: true)
        settle()
    }
}

/// A character CoreText sets no glyph for.
private struct Unset: Error {
    let index: Int
}

/// Runs `body` with `face` as the body face, in the test host's own defaults, and puts the face back after it.
@MainActor
private func withBodyFace(_ face: String, _ body: () throws -> Void) rethrows {
    let store = ThemeStore.shared
    let saved = store.bodyFace
    defer { store.bodyFace = saved }
    store.bodyFace = face
    try body()
}

@MainActor
@Suite(.serialized)
struct ListLayoutTests {
    /// L1: an item's text sits a list step per depth from the edge, 28, 56 and 84, whether its source indents a level
    /// with two spaces, four or a tab: the indentation takes no room.
    @Test func itemTextSitsAStepADepth() throws {
        let step = ThemeStore.shared.listStep
        try #require(step == 28, "the defaults")
        // The fixture's Nested work: each item's depth, the fixture's indent and the item.
        let items: [(depth: Int, indent: String, item: String)] = [
            (1, "", "- Schema"), (2, "  ", "- `deliveries` table"), (3, "    ", "- `id`, `subscriber_id`, `payload`"),
            (3, "    ", "- `attempt`, `next_attempt_at`, `last_error`"), (2, "  ", "- Index on `next_attempt_at` where `state = 'pending'`"),
            (1, "", "- Worker"), (2, "    ", "- Claim a batch of 100 (this level is indented with four spaces)"),
            (2, "    ", "- Send, then record the outcome in the same transaction, which is long enough to wrap under its own text"),
            (1, "", "- Rollout"), (2, "  ", "1. Staging for two days"), (2, "  ", "2. One region"), (2, "  ", "3. Everywhere"),
        ]
        for unit in [nil, "    ", "\t"] {
            let indents = items.map { item in unit.map { String(repeating: $0, count: item.depth - 1) } ?? item.indent }
            let head = "### Nested work\n\n"
            let editor = try Lists(head + zip(indents, items).map { $0 + $1.item }.joined(separator: "\n") + "\n")
            defer { editor.close() }
            var line = head.utf16.count
            for (indent, item) in zip(indents, items) {
                let content = line + indent.utf16.count + (item.item as NSString).range(of: " ").location + 1
                let x = try editor.x(content)
                #expect(abs(x - CGFloat(item.depth) * step) <= 0.5, "\(unit.debugDescription): \(item.item) at depth \(item.depth) starts at \(x)")
                line += indent.utf16.count + item.item.utf16.count + 1
            }
        }
    }

    /// L2: an item's wrapped lines and the lines of its later paragraphs start at its own text, in a quote too, where
    /// they stay while the caret shows its `>`.
    @Test func wrappedAndContinuationLinesStartAtTheItemsText() throws {
        let (step, inset) = (ThemeStore.shared.listStep, ThemeStore.shared.inset)
        let goal = "- Bound the work per subscriber, so one slow endpoint cannot starve the others or hold the batch for longer than the visibility timeout."
        let worker = "- Worker\n    - Send, then record the outcome in the same transaction, which is long enough to wrap under its own text"
        let loose = """
            - The first item has a paragraph of its own, long enough to wrap onto a second line so the hanging indent shows.

              It continues with a second paragraph inside the same item, which should line up with the item's text, not with the bullet.

            - The second item is short.
            """
        let quoted = "> - Quoted, the work per subscriber is bound so one slow endpoint cannot starve the others or hold the batch past its timeout."
        let editor = try Lists([goal, worker, loose, quoted, "End."].joined(separator: "\n\nPara.\n\n") + "\n")
        defer { editor.close() }
        for (start, textX, from) in [
            (editor.at("Bound"), step, 1), (editor.at("Send,"), 2 * step, 1), (editor.at("The first"), step, 1), (editor.at("It continues"), step, 0),
            (editor.at("Quoted,"), inset + step, 1),
        ] {
            let lines = try editor.lines(of: start)
            try #require(lines.count >= 2, "the paragraph at \(start) wraps")
            for (number, line) in lines.enumerated().dropFirst(from) {
                let x = try editor.textX(line.range)
                #expect(abs(x - textX) <= 0.5, "line \(number) of the paragraph at \(start) starts at \(x)")
            }
        }
        let item = editor.at("Quoted,")
        editor.place(item + 3)
        let marker = try #require(editor.view.textStorage?.attribute(.font, at: item - 4, effectiveRange: nil) as? NSFont)
        try #require(marker.pointSize > 1, "the caret shows the quote's `>`")
        let x = try editor.x(item)
        #expect(abs(x - (inset + step)) <= 0.5, "with its `>` showing, the quoted item's text starts at \(x)")
        for (number, line) in try editor.lines(of: item).enumerated().dropFirst() {
            let x = try editor.textX(line.range)
            #expect(abs(x - (inset + step)) <= 0.5, "with its `>` showing, line \(number) of the quoted item starts at \(x)")
        }
    }

    /// L3: Steps 1 to 12 set their numbers in ink2, each period's right edge 0.375 em left of the text at 28, in tabular
    /// figures when the body face has them (Seravek) and in its own otherwise (Charter, Avenir Next). A number wider
    /// than that room starts at its level's start and pushes only its own text.
    @Test(arguments: ["Seravek", "Charter", "Avenir Next"]) func numbersEndAtTheirRoom(face: String) throws {
        try withBodyFace(face) {
            let store = ThemeStore.shared
            try #require(store.bodySize == 16, "the defaults")
            let steps = [
                "Add the `deliveries` table and its index on `(next_attempt_at)`.", "Move the worker loop onto the table.",
                "Backfill pending retries from the in-memory queue during the deploy window, oldest first, so nothing waits longer than it would have.",
                "Ship behind `RETRY_QUEUE=postgres`.", "Watch the dashboard for a week.", "Remove the in-memory queue.", "Drop the flag.",
                "Write the runbook entry.", "Page the on-call rotation with the new alert.", "Announce the change in #platform.",
                "Close the incident follow-up.", "Archive the old metrics.",
            ].enumerated().map { "\($0.offset + 1). \($0.element)" }
            let editor = try Lists("## Steps\n" + steps.joined(separator: "\n") + "\n")
            defer { editor.close() }
            let storage = try #require(editor.view.textStorage)
            let (text, room) = (store.listStep, store.listStep - (0.375 * 16).rounded())
            for step in steps {
                let number = NSRange(location: editor.at(step), length: (step as NSString).range(of: " ").location)
                let font = try #require(storage.attribute(.font, at: number.location, effectiveRange: nil) as? NSFont)
                let settings = font.fontDescriptor.object(forKey: .featureSettings) as? [[String: Any]] ?? []
                let tabular = settings.contains {
                    $0[NSFontDescriptor.FeatureKey.typeIdentifier.rawValue] as? Int == kNumberSpacingType
                        && $0[NSFontDescriptor.FeatureKey.selectorIdentifier.rawValue] as? Int == kMonospacedNumbersSelector
                }
                #expect(face == "Seravek" ? tabular : font == store.bodyFont, "\(face): \(step.prefix(3)) is set in \(font)")
                #expect(storage.attribute(.foregroundColor, at: number.location, effectiveRange: nil) as? NSColor == store.color(.ink2))
                // The blank after the number starts where its period ends.
                let (left, right) = try (editor.x(number.location), editor.x(NSMaxRange(number)))
                let starts = try editor.x(NSMaxRange(number) + 1)
                if right - left <= room + 0.5 {
                    #expect(abs(right - room) <= 0.5 && abs(starts - text) <= 0.5, "\(face): \(step.prefix(3)) ends at \(right), its text at \(starts)")
                } else {
                    #expect(abs(left) <= 0.5 && abs(starts - (right + text - room)) <= 0.5, "\(face): \(step.prefix(3)) spans \(left) to \(right), its text at \(starts)")
                }
            }
        }
    }

    /// L4: a bullet draws a disc at depth 1, a ring at 2 and a square from 3, 0.3 em, 0.3 em and 0.24 em across,
    /// centered 0.75 em left of its item's text on the middle of its x-height, over its `-`.
    @Test func bulletsTakeTheirDepthsShape() throws {
        let store = ThemeStore.shared
        try #require(store.bodySize == 16 && store.listStep == 28, "the defaults")
        let text = "- one\n  - two\n    - three\n      - four\n\nEnd.\n"
        let editor = try Lists(text)
        defer { editor.close() }
        let font = store.bodyFont
        for (word, depth) in [("one", 1), ("two", 2), ("three", 3), ("four", 4)] {
            let content = editor.at(word)
            let marker = content - 2
            let textX = editor.edge + CGFloat(depth) * store.listStep
            let ink = try editor.ink(at: marker, leftOf: textX - 1)
            let baseline = try #require(editor.view.baseline(at: marker))
            #expect(abs(ink.center.x - (textX - 12)) <= 0.5 && abs(ink.center.y - (baseline - font.xHeight / 2)) <= 0.5, "\(word): centered at \(ink.center)")
            let across = depth < 3 ? 0.3 * 16 : 0.24 * 16
            #expect(abs(ink.box.width - across) <= 0.5 && abs(ink.box.height - across) <= 0.5, "\(word): \(ink.box.size) across")
            // A disc covers about pi/4 of its box, a ring with its 1 pt stroke about half, a square all of it.
            let shape = ink.fill < 0.65 ? "ring" : ink.fill < 0.92 ? "disc" : "square"
            #expect(shape == (depth == 1 ? "disc" : depth == 2 ? "ring" : "square"), "\(word): covers \(ink.fill) of its box")
            let dash = editor.rect(NSRange(location: marker, length: 1))
            #expect(ink.box.minX < dash.maxX && ink.box.maxX > dash.minX, "\(word): the shape \(ink.box) over the marker \(dash)")
        }
    }

    /// Code that opens a paragraph's, an item's or a task label's text keeps its chip inside that text's edge: the chip
    /// starts on the edge and the code `chipPad` right of it, opened by one backtick or a run of them. In mid-line the
    /// chip starts where the word space before it ends, `chipPad` left of the code, as before.
    @Test func codeThatOpensItsTextKeepsItsChipOnTheEdge() throws {
        let (step, pad) = (ThemeStore.shared.listStep, MarkdownStyler.chipPad)
        let text = "`deliveries` opens a paragraph.\n\n- `deliveries` table\n  - `id` field\n- [ ] `cargo test` passes\n- ``a`b`` ticks\n\nA mid-line `code` span.\n"
        let editor = try Lists(text)
        defer { editor.close() }
        let chips = editor.view.codeChips(in: NSRange(location: 0, length: text.utf16.count)).filter { !$0.button }.map { $0.rect }
        let spans: [(code: String, edge: CGFloat?)] = [("deliveries` opens", 0), ("deliveries` table", step), ("id`", 2 * step), ("cargo", step), ("a`b``", step), ("code`", nil)]
        try #require(chips.count == spans.count, "\(chips)")
        for (chip, span) in zip(chips, spans) {
            let code = editor.at(span.code)
            let (glyph, left) = try (editor.x(code), chip.minX - editor.edge)
            // In mid-line the hidden backtick sets where the word space before it ends.
            let edge = try span.edge ?? editor.x(code - 1)
            #expect(abs(left - edge) <= 0.5 && abs(glyph - edge - pad) <= 0.5, "\(span.code): the chip at \(left), the code at \(glyph), the edge at \(edge)")
        }
    }

    /// L5: in a tight list a one-line item's line sits 28 below the one before it and a wrapped item's lines 24 apart;
    /// in a loose list the blank line between items, and between an item's paragraphs, leaves 12 between their lines.
    @Test func itemsKeepTheirPitch() throws {
        let store = ThemeStore.shared
        try #require(store.bodySize == 16 && store.lineHeight == 1.5, "the defaults")
        let goals = [
            "- Survive a deploy: no pending retry is lost when the worker restarts.",
            "- Bound the work per subscriber, so one slow endpoint cannot starve the others or hold the batch for longer than the visibility timeout.",
            "- Keep the hot path to one query.",
        ]
        let steps = ["1. Move the worker loop onto the table.", "2. Watch the dashboard for a week.", "3. Drop the flag."]
        let loose = [
            "- The first item has a paragraph of its own, long enough to wrap onto a second line so the hanging indent shows.",
            "  It continues with a second paragraph inside the same item, which should line up with the item's text, not with the bullet.",
            "- The second item is short.", "- The third item ends the list.",
        ]
        let text = "## Goals\n\n" + goals.joined(separator: "\n") + "\n\n## Steps\n" + steps.joined(separator: "\n") + "\n\n### Loose list\n\n"
            + loose.joined(separator: "\n\n") + "\n\nA paragraph right after a list.\n"
        let editor = try Lists(text)
        defer { editor.close() }
        var oneLine = 0
        for list in [goals, steps] {
            let items = try list.map { try editor.lines(of: editor.at($0)).map(\.box) }
            for item in items {
                for (above, below) in zip(item, item.dropFirst()) {
                    #expect(abs(below.minY - above.minY - 24) <= 0.5, "a wrapped line \(below.minY - above.minY) below the one above it")
                }
            }
            for (above, below) in zip(items, items.dropFirst()) {
                let (last, first) = try (#require(above.last), #require(below.first))
                #expect(abs(first.minY - last.minY - 28) <= 0.5, "an item \(first.minY - last.minY) below the line above it")
                if above.count == 1 { oneLine += 1 }
            }
        }
        #expect(oneLine > 0, "a one-line item above another")
        let paragraphs = try loose.map { try editor.lines(of: editor.at($0.trimmingCharacters(in: .whitespaces))).map(\.box) }
        for (above, below) in zip(paragraphs, paragraphs.dropFirst()) {
            let (last, first) = try (#require(above.last), #require(below.first))
            #expect(abs(first.minY - last.maxY - 12) <= 0.5, "\(first.minY - last.maxY) between a loose list's paragraphs")
        }
    }

    /// L6: a task's label starts where a sibling bullet's text does, at each depth and in Seravek, Charter and Avenir
    /// Next, and stays there when its box is checked and with the caret in its brackets. A checked label is ink2.
    @Test(arguments: ["Seravek", "Charter", "Avenir Next"]) func taskLabelsStartAtTheirSiblingsText(face: String) throws {
        try withBodyFace(face) {
            let store = ThemeStore.shared
            let text = "- Bullet\n- [ ] Open\n- [x] Done\n  - Nested bullet\n  - [ ] Nested open\n  - [x] Nested done\n\nEnd.\n"
            let editor = try Lists(text)
            defer { editor.close() }
            let storage = try #require(editor.view.textStorage)
            for (bullet, labels) in [("Bullet", ["Open", "Done"]), ("Nested bullet", ["Nested open", "Nested done"])] {
                let sibling = try editor.x(editor.at(bullet))
                for label in labels {
                    let at = editor.at(label)
                    let checked = label.lowercased().hasSuffix("done")
                    #expect(storage.attribute(.foregroundColor, at: at, effectiveRange: nil) as? NSColor == store.color(checked ? .ink2 : .ink), "\(face): \(label)'s color")
                    let x = try editor.x(at)
                    #expect(abs(x - sibling) <= 0.5, "\(face): \(label) starts at \(x), \(bullet) at \(sibling)")
                    // The box's character: `[`, it, `]` and a blank come before the label.
                    let box = at - 3
                    editor.edit { editor.view.toggleTask(at: box) }
                    let toggled = try editor.x(at)
                    #expect(abs(toggled - x) <= 0.5, "\(face): \(label) moved from \(x) to \(toggled) when its box toggled")
                    editor.place(box)
                    #expect(storage.attribute(.dewlineBlock, at: box, effectiveRange: nil) == nil, "\(face): \(label)'s box shows its source")
                    let revealed = try editor.x(at)
                    #expect(abs(revealed - x) <= 0.5, "\(face): \(label) moved from \(x) to \(revealed) with the caret in its brackets")
                    editor.place(storage.length)
                    editor.edit { editor.view.toggleTask(at: box) }
                }
            }
        }
    }

    /// With the caret in its brackets, a task's run keeps the face's natural width: `[` to `]` is the advance of `[ ` or
    /// `[x`, and the dash to the label the advance of the whole run, so the dash starts left of its level, and left of the
    /// column at depth 1 when the run is wider than a step. The label keeps the x it has with the caret elsewhere.
    @Test(arguments: ["Seravek", "Charter", "Avenir Next"]) func aRevealedTaskKeepsItsBracketsWidth(face: String) throws {
        try withBodyFace(face) {
            let text = "- [ ] Open\n- [x] Done\n  - [ ] Nested open\n  - [x] Nested done\n\nEnd.\n"
            let editor = try Lists(text)
            defer { editor.close() }
            let font = ThemeStore.shared.bodyFont
            func advance(_ run: String, before next: String) -> CGFloat {
                let width = { (text: String) in NSAttributedString(string: text, attributes: [.font: font]).size().width }
                return width(run + next) - width(next)
            }
            for label in ["Open", "Done", "Nested open", "Nested done"] {
                let at = editor.at(label)
                let (dash, open, close) = (at - 6, at - 4, at - 2)
                let mark = (text as NSString).substring(with: NSRange(location: open + 1, length: 1))
                let hidden = try editor.x(at)
                editor.place(open + 1)
                let (shown, start, left, right) = try (editor.x(at), editor.x(dash), editor.x(open), editor.x(close))
                let (brackets, run) = (advance("[" + mark, before: "]"), advance("- [\(mark)] ", before: String(label.prefix(1))))
                print("\(face) \(label): [ to ] \(right - left) pt (natural \(brackets)), dash to label \(shown - start) pt (natural \(run)), dash at \(start), label at \(shown) (caret elsewhere \(hidden))")
                #expect(abs(right - left - brackets) <= 0.5, "\(face) \(label): [ to ] \(right - left), the face's \(brackets)")
                #expect(abs(shown - start - run) <= 0.5, "\(face) \(label): the run \(shown - start), the face's \(run)")
                #expect(abs(shown - hidden) <= 0.5, "\(face) \(label): moved from \(hidden) to \(shown) with the caret in its brackets")
                editor.place(text.utf16.count)
            }
        }
    }

    /// L7: a nested item's hidden indentation and marker hold no caret stop. Left from its text lands at the end of the
    /// line above; a click 30 pt left of its text lands on its marker, where typing goes into its text. Under a short
    /// line, whose end is nearer that click in x, the click and Up from the start of the line below land at its text.
    @Test func theCaretSkipsAnItemsIndentation() throws {
        let text = "- Worker\n    - Claim a batch of 100\n\nEnd.\n"
        let editor = try Lists(text)
        defer { editor.close() }
        let storage = try #require(editor.view.textStorage)
        let claim = editor.at("Claim")
        editor.place(claim)
        try #require(editor.view.selectedRange() == NSRange(location: claim, length: 0))
        editor.view.moveLeft(nil)
        #expect(editor.view.selectedRange() == NSRange(location: editor.at("\n    - Claim"), length: 0), "Left from the marker")
        editor.place(storage.length)
        let line = editor.rect(NSRange(location: claim, length: 1))
        try editor.click(at: NSPoint(x: editor.edge + editor.x(claim) - 30, y: line.midY))
        #expect(editor.view.selectedRange() == NSRange(location: claim, length: 0), "the click")
        #expect(storage.attribute(.foregroundColor, at: claim - 2, effectiveRange: nil) as? NSColor != NSColor.clear, "the marker shows")
        editor.type("x")
        #expect(editor.view.string == "- Worker\n    - xClaim a batch of 100\n\nEnd.\n")
        #expect(storage.attribute(.dewlineListMarker, at: claim - 2, effectiveRange: nil) as? Int == 2, "the line is still an item")
        let typed = try editor.x(claim)
        #expect(abs(typed - 2 * ThemeStore.shared.listStep) <= 0.5, "x starts the item's text, at \(typed)")
        let short = try Lists("- a\n    - b\n- c\n\nEnd.\n")
        defer { short.close() }
        let b = short.at("b")
        short.place(short.at("- c"))
        short.view.moveUp(nil)
        #expect(short.view.selectedRange() == NSRange(location: b, length: 0), "Up into the nested item")
        short.place(short.view.string.utf16.count)
        let row = short.rect(NSRange(location: b, length: 1))
        try short.click(at: NSPoint(x: short.edge + short.x(b) - 30, y: row.midY))
        #expect(short.view.selectedRange() == NSRange(location: b, length: 0), "the click under a short line")
    }

    /// L7: a caret set on a nested item's line, at its start or its marker, as Find, undo or opening a note at a line
    /// sets it, lands at the item's text.
    @Test func aCaretSetAtAnItemsMarkerLandsAtItsText() throws {
        let editor = try Lists("- a\n  - bc\n\nEnd.\n")
        defer { editor.close() }
        let b = editor.at("bc")
        for at in [b - 4, b - 2] {
            editor.place(b + 2)
            editor.place(at)
            #expect(editor.view.selectedRange() == NSRange(location: b, length: 0), "set at \(at)")
        }
    }
}
