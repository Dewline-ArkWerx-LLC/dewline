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

    /// Item 1: a note open in a window in the background draws its page after the window's first resize, which changes
    /// only the height and so fits no table again, and after each change of width, which fits each table once. In Source
    /// mode a change of width fits no table and draws the page too.
    @Test func aHeightOnlyResizeDrawsThePage() async throws {
        let window = try Window(Self.torture)
        defer { window.close() }
        let view = window.textView
        let frame = try #require(window.controller.window)
        #expect(!frame.isKeyWindow)
        await waitForMain { !view.styler.hasUnstyledText }
        let layout = try #require(view.textLayoutManager)
        layout.textViewportLayoutController.layoutViewport()
        var drawn = try Self.ink(in: view.visibleRect, of: view)
        try #require(drawn > 0, "no ink at 1440 x 900")
        for (size, source) in [(NSSize(width: 1440, height: 942), false), (NSSize(width: 900, height: 942), false), (NSSize(width: 1440, height: 942), false), (NSSize(width: 900, height: 942), true)] {
            if source, !view.styler.showsSource {
                // Option-Command-U.
                view.styler.toggleSource(restyling: NSRange(location: 0, length: view.textStorage!.length))
                await waitForMain { !view.styler.hasUnstyledText }
                layout.textViewportLayoutController.layoutViewport()
                drawn = try Self.ink(in: view.visibleRect, of: view)
                try #require(drawn > 0, "no ink in Source mode at \(frame.frame.size)")
            }
            let (restyles, width) = (view.styler.restyles, frame.frame.width)
            frame.setFrame(NSRect(origin: frame.frame.origin, size: size), display: false)
            let tables = size.width == width || source ? 0 : view.styler.tables.ranges.count
            #expect(view.styler.restyles - restyles == tables, "\(view.styler.restyles - restyles) restyles from \(width) wide to \(size), Source \(source)")
            await waitForMain()
            let shown = view.visibleRect.offsetBy(dx: -view.textContainerOrigin.x, dy: -view.textContainerOrigin.y)
            var laidOut = NSRect.null
            if let viewport = layout.textViewportLayoutController.viewportRange {
                layout.enumerateTextLayoutFragments(from: viewport.location) { fragment in
                    guard fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending else { return false }
                    if fragment.state == .layoutAvailable { laidOut = laidOut.union(fragment.layoutFragmentFrame) }
                    return true
                }
            }
            #expect(laidOut.minY <= max(shown.minY, 0) + 0.5 && laidOut.maxY >= shown.maxY - 0.5, "the viewport lays out \(laidOut), the view shows \(shown) at \(size), Source \(source)")
            let ink = try Self.ink(in: view.visibleRect, of: view)
            #expect(ink >= drawn / 2, "\(ink) ink pixels at \(size), Source \(source), \(drawn) before")
        }
    }

    /// The pixels of `rect` in `view`, one in 16, more than 0.3 in brightness off the paper at its top left corner.
    private static func ink(in rect: NSRect, of view: NSView) throws -> Int {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: bitmap)
        let paper = try #require(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB)).brightnessComponent
        var ink = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) where abs((bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.brightnessComponent ?? paper) - paper) > 0.3 {
                ink += 1
            }
        }
        return ink
    }

    /// The text display fixture, text-torture.md, its tables from `TableTests.backoff`.
    static let torture = """
        # Retry queue: design notes

        Status: **draft** \u{00B7} Owner: platform \u{00B7} Updated 27 Nov 2026

        Today a failed delivery is retried in memory, so a deploy drops every pending retry. This plan moves retries into Postgres and gives each subscriber its own backoff, with a cap the subscriber can lower but never raise.

        The worker claims a batch with `SELECT \u{2026} FOR UPDATE SKIP LOCKED`, sends each event, and writes the outcome in the same transaction. A crash between the send and the write sends the event again, so every consumer must be idempotent.

        ## Goals

        - Survive a deploy: no pending retry is lost when the worker restarts.
        - Bound the work per subscriber, so one slow endpoint cannot starve the others or hold the batch for longer than the visibility timeout.
        - Keep the hot path to one query.

        ## Steps
        1. Add the `deliveries` table and its index on `(next_attempt_at)`.
        2. Move the worker loop onto the table.
        3. Backfill pending retries from the in-memory queue during the deploy window, oldest first, so nothing waits longer than it would have.
        4. Ship behind `RETRY_QUEUE=postgres`.
        5. Watch the dashboard for a week.
        6. Remove the in-memory queue.
        7. Drop the flag.
        8. Write the runbook entry.
        9. Page the on-call rotation with the new alert.
        10. Announce the change in #platform.
        11. Close the incident follow-up.
        12. Archive the old metrics.

        ### Nested work

        - Schema
          - `deliveries` table
            - `id`, `subscriber_id`, `payload`
            - `attempt`, `next_attempt_at`, `last_error`
          - Index on `next_attempt_at` where `state = 'pending'`
        - Worker
            - Claim a batch of 100 (this level is indented with four spaces)
            - Send, then record the outcome in the same transaction, which is long enough to wrap under its own text
        - Rollout
          1. Staging for two days
          2. One region
          3. Everywhere

        ### Loose list

        - The first item has a paragraph of its own, long enough to wrap onto a second line so the hanging indent shows.

          It continues with a second paragraph inside the same item, which should line up with the item's text, not with the bullet.

        - The second item is short.

        - The third item ends the list.

        A paragraph right after a list. It should sit one paragraph gap below the last item, no closer and no farther than the gap between two paragraphs.
        A heading can follow a paragraph with no blank line:
        ### Tasks

        - [x] Write the migration
        - [x] Review the index with the DBA
        - [ ] Load test at 10\u{00D7} peak
          - [ ] Generate the replay file
          - [ ] Run it against staging for an hour
        - [ ] Update the runbook

        """ + "\n" + TableTests.backoff + "\n" + """
        ## Notes

        > A crash between the send and the write sends the event again. Consumers must treat the event id as an idempotency key.
        >
        > - Dedupe on `event_id`
        > - Keep the key for 24 hours

        > [!warning] Deploy order
        > Run the migration before the new worker starts, or the worker fails its first claim.

        ---

        ```rust
        pub fn next_attempt(attempt: u32, now: Instant) -> Instant {
            let wait = Duration::from_secs(2u64.saturating_pow(attempt + 1).min(3600));
            now + wait
        }
        ```

        A footnote reference sits here.[^1] The paragraph after a code block should sit at the same gap as after any other block.

        #### Small heading

        Text under a fourth-level heading.

        ##### Smaller heading

        ###### Smallest heading

        [^1]: The cap is per subscriber; see the API reference.

        """
}
