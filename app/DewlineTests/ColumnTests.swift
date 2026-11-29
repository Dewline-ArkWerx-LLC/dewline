import AppKit
import Testing
@testable import Dewline

/// The column on the pane, and the chips, line breaks and code lines inside it.
@MainActor @Suite(.serialized)
struct ColumnTests {
    /// A note open in a folder window, never shown, at `size` with its sidebar showing.
    @MainActor
    private struct Window {
        let folder: URL
        let controller: MainWindowController
        let textView: EditorTextView

        init(_ text: String, size: NSSize = NSSize(width: 1440, height: 900)) throws {
            folder = URL(filePath: NSTemporaryDirectory()).resolvingSymlinksInPath().appending(path: "dewline-column-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let note = folder.appending(path: "note.md")
            try Data(text.utf8).write(to: note)
            controller = MainWindowController(folder: Folder(folder))
            controller.open(note, newTab: false)
            let window = try #require(controller.window)
            window.setFrame(NSRect(origin: .zero, size: size), display: false)
            window.contentView?.layoutSubtreeIfNeeded()
            textView = try #require(controller.textView)
        }

        func close() {
            (controller.document as? NSDocument)?.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// A note in a window of its own, never ordered front.
    @MainActor
    private struct Editor {
        let window: NSWindow
        let view: EditorTextView

        init(_ text: String, width: CGFloat = 760) {
            let scrollView = EditorTextView.scrollView()
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scrollView
            view = scrollView.documentView as! EditorTextView
            view.string = text
            view.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        }

        /// Where CoreText sets the glyph of the character at `location`, in the view.
        func glyphX(at location: Int) throws -> CGFloat {
            let layout = try #require(view.textLayoutManager)
            let content = try #require(layout.textContentManager)
            let at = try #require(content.location(content.documentRange.location, offsetBy: location))
            layout.ensureLayout(for: NSTextRange(location: at))
            let fragment = try #require(layout.textLayoutFragment(for: at))
            let offset = content.offset(from: fragment.rangeInElement.location, to: at)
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
    }

    /// In a 1440 x 900 window with the sidebar showing, the column centers on what the pane shows, the rail's width
    /// kept out, with either scroller style, and a heading's markers hanging in the margin move nothing.
    @Test func theColumnCentersOnThePane() throws {
        let text = "# Retry queue: design notes\n\nToday a failed delivery is retried in memory, so a deploy drops every pending retry.\n\n## Goals\n\n- Survive a deploy.\n"
        for style in [NSScroller.Style.overlay, .legacy] {
            let window = try Window(text)
            defer { window.close() }
            let view = window.textView
            let scrollView = try #require(view.enclosingScrollView)
            try #require(window.controller.sidebar.view.frame.width > 100, "the sidebar is \(window.controller.sidebar.view.frame.width) pt")
            scrollView.scrollerStyle = style
            window.controller.window?.contentView?.layoutSubtreeIfNeeded()
            view.setSelectedRange(NSRange(location: 28, length: 0))
            view.scrollRangeToVisible(view.selectedRange())
            let clip = scrollView.contentView
            let container = try #require(view.textContainer)
            let padding = container.lineFragmentPadding
            let middle = view.textContainerOrigin.x + padding + (container.column - 2 * padding) / 2
            let center = clip.convert(NSPoint(x: middle, y: 0), from: view).x
            // An overlay rail is over the pane's right edge; a legacy one takes its own room.
            let rail = scrollView.scrollerStyle == .overlay ? Rail.width : 0
            let visible = clip.visibleRect
            #expect(
                abs(center - (visible.midX - rail / 2)) <= 1,
                "\(style): column center \(center), visible \(visible), view \(view.frame), bounds \(view.bounds), inset \(view.textContainerInset)")
            // The text sets and draws at the column's edge: its first glyph there, and its first ink.
            let edge = view.textContainerOrigin.x + padding
            let today = (text as NSString).range(of: "Today").location
            let glyph = view.convert(try #require(view.window).convertFromScreen(view.firstRect(forCharacterRange: NSRange(location: today, length: 1), actualRange: nil)), from: nil)
            #expect(abs(glyph.minX - edge) <= 0.5, "\(style): the paragraph at \(glyph.minX), the column's edge at \(edge)")
            let band = NSRect(x: edge - 24, y: glyph.minY, width: 48, height: glyph.height).integral
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: band))
            view.cacheDisplay(in: band, to: bitmap)
            let paper = try #require(bitmap.colorAt(x: 0, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB)).brightnessComponent
            let scale = CGFloat(bitmap.pixelsWide) / band.width
            let ink = (0..<bitmap.pixelsWide).first { x in
                (0..<bitmap.pixelsHigh).contains { y in abs((bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? paper) - paper) > 0.3 }
            }
            let inkX = band.minX + CGFloat(try #require(ink)) / scale
            #expect(inkX >= edge - 0.5 && inkX <= edge + 2, "\(style): the paragraph's ink at \(inkX), the column's edge at \(edge)")
        }
    }

    /// A hidden code span's chip starts `chipPad` left of its code's first glyph, whatever kern its opening backtick takes.
    @Test func aChipStandsChipPadLeftOfItsCode() throws {
        let editor = Editor("Run `make` now.\n")
        let storage = try #require(editor.view.textStorage)
        for kern: CGFloat in [3, 1, 0] {
            storage.addAttribute(.kern, value: kern, range: NSRange(location: 4, length: 1))
            let chip = try #require(editor.view.codeChips(in: NSRange(location: 0, length: storage.length)).first).rect
            let glyph = try editor.glyphX(at: 5)
            #expect(abs(chip.minX - (glyph - MarkdownStyler.chipPad)) <= 0.5, "the chip at \(chip.minX), the code at \(glyph), the kern \(kern)")
        }
    }

    /// No line breaks between a number and its unit of 1 to 3 letters.
    @Test func aNumberKeepsItsUnitOnItsLine() {
        let text = "The worker gives up after a 10 s connect timeout and moves on to the next host on the list at once.\n"
        let editor = Editor(text)
        let ten = (text as NSString).range(of: "10 s").location
        var lines = Set<CGFloat>()
        for width in stride(from: 280, through: 1000, by: 3) {
            editor.window.setContentSize(NSSize(width: CGFloat(width), height: 400))
            let (number, unit) = (editor.view.firstRect(forCharacterRange: NSRange(location: ten, length: 1), actualRange: nil), editor.view.firstRect(forCharacterRange: NSRange(location: ten + 3, length: 1), actualRange: nil))
            lines.insert(unit.minY)
            #expect(abs(number.minY - unit.minY) < 1, "window \(width) pt")
        }
        // The widths tried wrap the sentence at more than one place.
        #expect(lines.count > 1)
    }

    /// A wrapped code line hangs 8 columns past its own leading blanks, past the next nesting level.
    @Test func aWrappedCodeLineHangsEightColumnsPastItsIndent() throws {
        let text = "Above\n\n```\n  let x = 1\n```\n\nBelow\n"
        let editor = Editor(text)
        let storage = try #require(editor.view.textStorage)
        let at = (text as NSString).range(of: "  let").location
        let style = try #require(storage.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle)
        let font = try #require(storage.attribute(.font, at: at, effectiveRange: nil) as? NSFont)
        let space = NSAttributedString(string: " ", attributes: [.font: font]).size().width
        #expect(abs(style.headIndent - style.firstLineHeadIndent - 10 * space) < 0.01)
    }
}
