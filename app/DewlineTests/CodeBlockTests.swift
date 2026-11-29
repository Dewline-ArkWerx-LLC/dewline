import AppKit
import ObjectiveC
import Testing
@testable import Dewline

/// An editor in a window that is never ordered front, so never key: a window in the background.
@MainActor
private struct Editor {
    let window: NSWindow
    let view: EditorTextView

    init(_ text: String) {
        let scrollView = EditorTextView.scrollView()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        view = scrollView.documentView as! EditorTextView
        view.string = text
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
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
        let range = NSRange(location: find(string), length: string.utf16.count)
        return view.convert(window.convertFromScreen(view.firstRect(forCharacterRange: range, actualRange: nil)), from: nil)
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
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        let pub = try #require(content.location(content.documentRange.location, offsetBy: editor.find("pub")))
        let line = try editor.lineBox(at: editor.find("pub"))
        // Compared by resolved value: a ThemeStore change, from a suite running beside this one, rebuilds the store's
        // dynamic colors as new objects.
        func resolved(_ color: NSColor?) -> NSColor? {
            var result: NSColor?
            view.effectiveAppearance.performAsCurrentDrawingAppearance { result = color?.usingColorSpace(.sRGB) }
            return result
        }
        func keyword() -> Bool {
            var color: NSColor?
            layout.enumerateRenderingAttributes(from: pub, reverse: false) { _, attributes, range in
                if range.contains(pub) { color = attributes[.foregroundColor] as? NSColor }
                return false
            }
            return color != nil && resolved(color) == resolved(ThemeStore.shared.color(.codeKeyword))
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
}
