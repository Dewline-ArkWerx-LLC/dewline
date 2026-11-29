import AppKit
import ObjectiveC
import Testing
@testable import Dewline

/// An editor in a window that is never ordered front, so never key: a window in the background.
@MainActor
private struct Editor {
    let window: NSWindow
    let view: EditorTextView

    init(_ text: String, caret: Int? = nil, width: CGFloat = 760) {
        let scrollView = EditorTextView.scrollView()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        view = scrollView.documentView as! EditorTextView
        view.string = text
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: caret ?? text.utf16.count, length: 0))
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
    }

    /// Empties the view first: a closed window's text system stays alive for a while, still holding the text.
    func close() {
        view.string = ""
        window.contentView = nil
        window.close()
    }

    func find(_ string: String) -> Int {
        (view.string as NSString).range(of: string).location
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

    /// `firstRect(forCharacterRange:)` of `string` in the view.
    func frame(_ string: String) -> NSRect {
        frame(NSRange(location: find(string), length: string.utf16.count))
    }

    func frame(_ range: NSRange) -> NSRect {
        view.convert(window.convertFromScreen(view.firstRect(forCharacterRange: range, actualRange: nil)), from: nil)
    }

    /// The well of the code block holding `first`, from its line to the one holding `last`.
    func well(_ first: String, _ last: String) throws -> NSRect {
        let code = try #require(view.textStorage!.attribute(.dewlineCode, at: find(first), effectiveRange: nil) as? CodeWell)
        return view.codeWell(code, top: frame(first), bottom: frame(last))
    }

    /// `color` as `view` draws it, to compare by value: a ThemeStore change, from a suite running beside this one,
    /// rebuilds the store's dynamic colors as new objects.
    func resolved(_ color: NSColor?) -> NSColor? {
        var result: NSColor?
        view.effectiveAppearance.performAsCurrentDrawingAppearance { result = color?.usingColorSpace(.sRGB) }
        return result
    }

    /// The foreground color TextKit 2 renders the character at `location` in, over its storage's.
    func renderedColor(at location: Int) -> NSColor? {
        guard let layout = view.textLayoutManager, let content = layout.textContentManager,
            let at = content.location(content.documentRange.location, offsetBy: location)
        else { return nil }
        var color: NSColor?
        layout.enumerateRenderingAttributes(from: at, reverse: false) { _, attributes, range in
            if range.contains(at) { color = attributes[.foregroundColor] as? NSColor }
            return false
        }
        return resolved(color)
    }

    /// The pixel of the glyphs of `range` farthest in color from the code well, as `view` draws them.
    func farthestFromWell(_ range: NSRange) throws -> NSColor {
        let glyphs = frame(range).integral
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: glyphs))
        view.cacheDisplay(in: glyphs, to: bitmap)
        let well = try #require(resolved(ThemeStore.shared.color(.codeBackground)))
        var farthest = well
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), distance(pixel, well) > distance(farthest, well) else { continue }
                farthest = pixel
            }
        }
        return farthest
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

private func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
    abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
}

/// The rects `view` is marked for display in through `setNeedsDisplay(_:)`, until `stop()`.
@MainActor
private final class DisplayMarks {
    private(set) var rects: [NSRect] = []
    private let method: Method
    private let original: IMP

    init(_ view: NSView) throws {
        let selector = NSSelectorFromString("setNeedsDisplayInRect:")
        method = try #require(class_getInstanceMethod(type(of: view), selector))
        original = method_getImplementation(method)
        let call = unsafeBitCast(original, to: (@convention(c) (NSView, Selector, NSRect) -> Void).self)
        let record: @convention(block) (NSView, NSRect) -> Void = { [weak self, weak view] receiver, rect in
            if receiver === view { MainActor.assumeIsolated { self?.rects.append(rect) } }
            call(receiver, selector, rect)
        }
        method_setImplementation(method, imp_implementationWithBlock(record))
    }

    func stop() {
        method_setImplementation(method, original)
    }
}

/// Fenced code's colors, and the reach of a task box's click.
@MainActor
struct CodeBlockTests {
    /// Item 7: a block's spans color the lines already shown and mark the view for display over them, so a window in
    /// the background draws them again in color.
    @Test func highlightsRedrawTheLinesShown() async throws {
        let editor = Editor("Intro\n\n```rust\npub fn wait() -> Instant {\n    Instant::now()\n}\n```\n")
        defer { editor.close() }
        let view = editor.view
        let line = try editor.lineBox(at: editor.find("pub"))
        func keyword() -> Bool {
            let color = editor.renderedColor(at: editor.find("pub"))
            return color != nil && color == editor.resolved(ThemeStore.shared.color(.codeKeyword))
        }
        let marks = try DisplayMarks(view)
        defer { marks.stop() }
        await waitForMain(until: keyword)
        // Over the line, not the whole view, which `needsDisplay = true` marks.
        #expect(marks.rects.contains { $0.contains(line) && $0.height < view.bounds.height }, "marked \(marks.rects), the line at \(line)")
    }

    /// Item 14: a click on a task's first line from 3 pt left of its box to its label's text toggles the box, even
    /// 12 pt above the box's center; a click on the label is left to place the caret.
    @Test func aTaskBoxTakesClicksAcrossItsLine() throws {
        let text = "- [ ] Buy milk\n- [ ] Call home\n\nEnd\n"
        let editor = Editor(text)
        defer { editor.close() }
        let view = editor.view
        let item = editor.find("- [ ] Call")
        let fragment = try #require(editor.fragment(at: item) as? BlockFragment)
        let box = try #require(fragment.taskBoxRect).offsetBy(
            dx: view.textContainerOrigin.x + fragment.layoutFragmentFrame.minX, dy: view.textContainerOrigin.y + fragment.layoutFragmentFrame.minY
        )
        let above = NSPoint(x: box.midX, y: box.midY - 12)
        let line = try editor.lineBox(at: item)
        #expect(line.contains(above), "\(above) is off the item's line \(line)")
        let label = editor.frame("Call")
        #expect(view.taskBox(at: NSPoint(x: label.midX, y: label.midY)) == nil)
        // A miss would go on to NSTextView's mouse tracking, which waits for a mouse up that never comes.
        try #require(view.taskBox(at: above) == item + 3)
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: view.convert(above, to: nil), modifierFlags: [], timestamp: 0, windowNumber: editor.window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        editor.edit { view.mouseDown(with: click) }
        #expect(view.string == "- [ ] Buy milk\n- [x] Call home\n\nEnd\n")
    }

    /// Item 4: a block whose spans arrive while it is out of view, in a window in the background, is colored when it
    /// scrolls in: in its rendering attributes and in its pixels.
    @Test func codeColorsWhenItScrollsIntoView() async throws {
        let prose = (1...150).map { "Line \($0) of the prose above the code." }.joined(separator: "\n")
        let editor = Editor(prose + "\n\n```rust\npub fn wait() -> Instant {\n    Instant::now()\n}\n```\n", caret: 0)
        defer { editor.close() }
        let view = editor.view
        let highlights = view.styler.highlights
        await waitForMain { highlights.entries.contains { !$0.spans.isEmpty } }
        let pub = NSRange(location: editor.find("pub"), length: 3)
        try #require(!view.visibleRect.intersects(editor.frame(pub)), "the code shows before the scroll")
        view.scrollRangeToVisible(pub)
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        let keyword = try #require(editor.resolved(ThemeStore.shared.color(.codeKeyword)))
        let ink = try #require(editor.resolved(ThemeStore.shared.color(.ink)))
        #expect(editor.renderedColor(at: pub.location) == keyword, "pub renders in \(String(describing: editor.renderedColor(at: pub.location)))")
        // The pixel farthest from the well's color is nearer the keyword's color than the code's ink.
        let farthest = try editor.farthestFromWell(pub)
        #expect(distance(farthest, keyword) < distance(farthest, ink), "pub draws in \(farthest), the keyword color \(keyword), the ink \(ink)")
    }

    /// Round 4: in Focus, code outside the caret's block takes the dim like any other text, also when it scrolls into
    /// view, and code inside the caret's block keeps its colors, in its rendering attributes and in its pixels.
    @Test func focusDimsCodeOutsideTheCaretsBlockAndColorsItInside() async throws {
        let prose = (1...150).map { "Line \($0) of the prose above the code." }.joined(separator: "\n")
        let editor = Editor(prose + "\n\n```rust\npub fn wait() -> Instant {\n    Instant::now()\n}\n```\n", caret: 0)
        defer { editor.close() }
        let view = editor.view
        let highlights = view.styler.highlights
        await waitForMain { highlights.entries.contains { !$0.spans.isEmpty } }
        view.focusMode = true
        let pub = NSRange(location: editor.find("pub"), length: 3)
        try #require(!view.visibleRect.intersects(editor.frame(pub)), "the code shows before the scroll")
        view.scrollRangeToVisible(pub)
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        let dim = try #require(editor.resolved(ThemeStore.shared.color(.syntax)))
        let keyword = try #require(editor.resolved(ThemeStore.shared.color(.codeKeyword)))
        let ink = try #require(editor.resolved(ThemeStore.shared.color(.ink)))
        #expect(editor.renderedColor(at: pub.location) == dim, "with the caret above, pub renders in \(String(describing: editor.renderedColor(at: pub.location)))")
        view.setSelectedRange(NSRange(location: pub.location, length: 0))
        #expect(editor.renderedColor(at: pub.location) == keyword, "with the caret in the code, pub renders in \(String(describing: editor.renderedColor(at: pub.location)))")
        let farthest = try editor.farthestFromWell(pub)
        #expect(distance(farthest, keyword) < distance(farthest, ink), "pub draws in \(farthest), the keyword color \(keyword), the ink \(ink)")
        view.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(editor.renderedColor(at: pub.location) == dim, "with the caret above again, pub renders in \(String(describing: editor.renderedColor(at: pub.location)))")
    }

    /// Item 6, round 5: a code well starts at the text edge, its code `CodeFences.padding` inside it, and is as wide as
    /// the column, or as the room right of the text edge when its widest line is wider than the column; code wider than
    /// that room wraps inside the well. The fixture's Rust block does so at 900 and at 1440.
    @Test func wideWellsStartAtTheTextEdge() throws {
        let broad = String(repeating: "let x = 1; ", count: 7) + "done"
        let wider = String(repeating: "let z = 3; ", count: 10) + "stop"
        let long = String(repeating: "let y = 2; ", count: 40) + "end"
        let rust = "pub fn next_attempt(attempt: u32, now: Instant) -> Instant {\n    let wait = Duration::from_secs(2u64.saturating_pow(attempt + 1).min(3600));\n    now + wait\n}"
        let note = "Intro\n\n```\n\(broad)\n```\n\n```\n\(wider)\n```\n\n```\nshort\n```\n\n```\n\(long)\n```\n\n```rust\n\(rust)\n```\n\nAfter\n"
        let editor = Editor(note, caret: 0, width: 1200)
        defer { editor.close() }
        let view = editor.view
        let container = try #require(view.textContainer as? MeasureContainer)
        let padding = container.lineFragmentPadding
        var start: CGFloat { view.textContainerOrigin.x + padding }
        var end: CGFloat { start + container.column - 2 * padding }
        var right: CGFloat { start + container.size.width - 2 * padding }
        let text = view.string as NSString
        func code(_ first: String) -> CGFloat {
            (view.textStorage!.attribute(.dewlineCode, at: editor.find(first), effectiveRange: nil) as? CodeWell)?.width ?? 0
        }
        func inside(_ code: String, _ well: NSRect) {
            let range = text.range(of: code)
            for at in stride(from: range.location, to: NSMaxRange(range), by: 7) where ![0x20, 0x0A].contains(text.character(at: at)) {
                let glyph = editor.frame(NSRange(location: at, length: 1))
                #expect(glyph.minX >= well.minX + CodeFences.padding - 0.5 && glyph.maxX <= well.maxX - CodeFences.padding + 0.5, "\(glyph) in the well \(well)")
            }
        }
        let broadWell = try editor.well("let x", "done")
        try #require(code("let x") > end - start && code("let x") < right - start, "the code \(code("let x")) wide, the column \(start)...\(end), the room to \(right)")
        #expect(abs(broadWell.minX - start) <= 0.5 && abs(broadWell.maxX - right) <= 0.5, "the well \(broadWell), the text edge \(start), the room to \(right)")
        #expect(abs(editor.frame("let x").minX - broadWell.minX - CodeFences.padding) <= 0.5, "the code at \(editor.frame("let x").minX) in the well \(broadWell)")
        #expect(abs(editor.frame("done").minY - editor.frame("let x").minY) < 1, "the line wraps in a well \(broadWell) wide enough for it")
        let widerWell = try editor.well("let z", "stop")
        try #require(code("let z") > right - start, "the code \(code("let z")) wide, the room to \(right)")
        #expect(abs(widerWell.minX - start) <= 0.5 && abs(widerWell.maxX - right) <= 0.5, "the well \(widerWell), the text edge \(start), the room to \(right)")
        #expect(editor.frame("stop").minY > editor.frame("let z").minY, "the line wraps inside the well \(widerWell)")
        inside(wider, widerWell)
        let capped = try editor.well("let y", "end")
        #expect(abs(capped.minX - start) <= 0.5 && abs(capped.maxX - right) <= 0.5, "the well \(capped), the text edge \(start), the room to \(right)")
        inside(long, capped)
        #expect(editor.frame("end").minY > editor.frame("let y").minY)
        let narrow = try editor.well("short", "short")
        #expect(abs(narrow.minX - start) <= 0.5 && abs(narrow.maxX - end) <= 0.5, "the well \(narrow), the column \(start)...\(end)")
        for width: CGFloat in [900, 1440] {
            editor.window.setContentSize(NSSize(width: width, height: 640))
            view.scrollRangeToVisible(text.range(of: rust))
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            let well = try editor.well("pub fn", "now + wait")
            print("At \(width): the Rust well from \(well.minX), \(well.width) wide, to \(well.maxX); the text edge \(start), the column's edge \(end), the room's \(right)")
            try #require(code("pub fn") > end - start, "the code \(code("pub fn")) wide, the column \(start)...\(end)")
            #expect(abs(well.minX - start) <= 0.5 && abs(well.maxX - right) <= 0.5, "at \(width), the well \(well), the text edge \(start), the room to \(right)")
            inside(rust, well)
        }
    }

    /// Item 8: a code line that wraps keeps its closing brace on the line of the word before it, breaking at a blank.
    @Test func aWrappedCodeLineKeepsItsBraceWithIt() throws {
        let editor = Editor("Intro\n\n```rust\npub fn next_attempt_at(attempt: u32, now: Instant) -> Instant {\n    now\n}\n```\n\nAfter\n", caret: 0)
        defer { editor.close() }
        let text = editor.view.string as NSString
        let (line, brace, instant) = (editor.find("pub"), editor.find("{"), editor.find("Instant {"))
        var wrapped = 0
        for width in stride(from: 480, through: 760, by: 2) {
            editor.window.setContentSize(NSSize(width: CGFloat(width), height: 640))
            let lines = try editor.fragment(at: line).textLineFragments.map { line + $0.characterRange.location }
            let start = try #require(lines.last { $0 <= brace })
            guard start > line else { continue }
            wrapped += 1
            #expect(start <= instant && text.character(at: start - 1) == 0x20, "the brace's line starts at \(text.substring(from: start)) in a \(width) pt window")
        }
        // The widths tried wrap the line.
        #expect(wrapped > 0)
    }
}
