import AppKit
import Testing
@testable import Dewline

/// An editor in a window that is never ordered front.
@MainActor
private struct Editor {
    let window: NSWindow
    let view: EditorTextView
    let text: String

    init(_ text: String, caret: Int, folder: URL? = nil) {
        self.text = text
        let scrollView = EditorTextView.scrollView()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        view = scrollView.documentView as! EditorTextView
        view.documentFolder = folder
        view.string = text
        window.makeFirstResponder(view)
        place(caret)
    }

    func place(_ caret: Int) {
        view.setSelectedRange(NSRange(location: caret, length: 0))
    }

    func attribute(_ key: NSAttributedString.Key, at index: Int) -> Any? {
        view.textStorage!.attribute(key, at: index, effectiveRange: nil)
    }

    func hidden(_ index: Int) -> Bool {
        (attribute(.font, at: index) as! NSFont).pointSize < 1
    }

    func color(at index: Int) -> NSColor? {
        attribute(.foregroundColor, at: index) as? NSColor
    }

    func role(at index: Int) -> BlockLine.Role? {
        (attribute(.dewlineBlock, at: index) as? BlockLine)?.role
    }

    func isCollapsed(_ index: Int) -> Bool {
        guard case .collapsed? = role(at: index) else { return false }
        return true
    }

    func picture(at index: Int) -> BlockPicture? {
        guard case .picture(let picture, _)? = role(at: index) else { return nil }
        return picture
    }

    func summary(at index: Int) -> String? {
        guard case .summary(let line)? = role(at: index) else { return nil }
        return line.string
    }

    /// The spans of `kind`, in document offsets.
    func spans(_ kind: SyntaxSpan.Kind) -> [SyntaxSpan] {
        view.styler.map.blocks(in: NSRange(location: 0, length: (text as NSString).length))
            .flatMap { block in block.spans.map { $0.shifted(by: block.range.location) } }.filter { $0.kind == kind }
    }

    /// Visits every offset and checks that the text is the same, byte for byte.
    func expectBytesKept() {
        for caret in 0...(text as NSString).length { place(caret) }
        #expect(view.string == text)
        #expect(view.string.data(using: .utf8) == text.data(using: .utf8))
    }
}

@MainActor
struct ConstructTests {
    @Test func highlightWashesItsTextAndHidesItsMarkers() {
        let text = "A ==bright== day\n"
        let editor = Editor(text, caret: 16)
        #expect([2, 3, 10, 11].allSatisfy { editor.hidden($0) })
        #expect(editor.attribute(.backgroundColor, at: 5) != nil)
        #expect(!editor.hidden(5))
        editor.place(6)
        #expect(!editor.hidden(2) && !editor.hidden(10), "revealed under the caret")
        #expect(editor.attribute(.backgroundColor, at: 5) != nil)
        editor.expectBytesKept()
    }

    @Test func commentsAreDimWithTheirMarkersHidden() {
        let text = "Say %%aside%% here\n"
        let editor = Editor(text, caret: 0)
        #expect(editor.hidden(4) && editor.hidden(11))
        #expect(editor.color(at: 7) == ThemeStore.shared.color(.ink2))
        editor.place(8)
        #expect(!editor.hidden(4) && !editor.hidden(12))
        #expect(editor.color(at: 7) == ThemeStore.shared.color(.ink2))
        editor.expectBytesKept()
    }

    @Test func tagsAreDimTokensThatKeepTheirHash() {
        let text = "Plan #idea now\n"
        let editor = Editor(text, caret: 0)
        #expect(editor.spans(.tag).count == 1)
        for caret in [0, 7] {
            editor.place(caret)
            #expect(!editor.hidden(5), "the # shows")
            #expect(editor.color(at: 5) == ThemeStore.shared.color(.ink2))
            #expect(editor.color(at: 8) == ThemeStore.shared.color(.ink2))
            #expect(editor.attribute(.backgroundColor, at: 6) != nil)
        }
        #expect(editor.color(at: 1) == ThemeStore.shared.color(.ink))
        editor.expectBytesKept()
    }

    @Test func footnoteReferencesAreSuperscriptAndFindTheirDefinition() {
        let text = "Text[^1] more.\n\n[^1]: The note,\n    on two lines.\n"
        let editor = Editor(text, caret: 0)
        #expect(editor.hidden(4) && editor.hidden(5) && editor.hidden(7))
        let offset = editor.attribute(.baselineOffset, at: 6) as? NSNumber
        #expect((offset?.doubleValue ?? 0) > 0)
        #expect((editor.attribute(.font, at: 6) as! NSFont).pointSize < MarkdownStyler.bodyFont.pointSize)
        editor.place(6)
        #expect(!editor.hidden(4) && !editor.hidden(7))
        let definition = editor.view.footnoteDefinition("1")
        #expect(definition?.text == "The note, on two lines.")
        #expect(definition?.range.location == 16)
        #expect(editor.view.footnoteDefinition("2") == nil)
        editor.expectBytesKept()
    }

    /// The title is semibold, H4's weight; a callout's body and a quote's are roman, in ink and in ink2.
    @Test func calloutsHideTheirTypeAndBoldTheirTitle() {
        let text = "> [!warning] Careful now\n> body\n\nEnd\n\n> A quote\n"
        let editor = Editor(text, caret: NSMaxRange((text as NSString).range(of: "End")))
        #expect([0, 2, 5, 11].allSatisfy { editor.hidden($0) })
        #expect(editor.attribute(.dewlineCallout, at: 14) as? String == "warning")
        #expect(editor.attribute(.dewlineCallout, at: 27) as? String == "warning")
        #expect(editor.attribute(.dewlineCallout, at: 33) == nil)
        let store = ThemeStore.shared
        let title = editor.attribute(.font, at: 14) as! NSFont
        #expect(title == store.heading(4).font, "the title is \(title)")
        let body = editor.attribute(.font, at: 27) as! NSFont
        #expect(!body.fontDescriptor.symbolicTraits.contains(.bold) && !body.fontDescriptor.symbolicTraits.contains(.italic), "the body is \(body)")
        #expect(editor.color(at: 27) == store.color(.ink) && editor.color(at: 14) == store.color(.ink))
        let quote = (text as NSString).range(of: "A quote").location
        #expect(!(editor.attribute(.font, at: quote) as! NSFont).fontDescriptor.symbolicTraits.contains(.italic))
        #expect(editor.color(at: quote) == store.color(.ink2))
        let titleIndent = (editor.attribute(.paragraphStyle, at: 14) as! NSParagraphStyle).firstLineHeadIndent
        let bodyIndent = (editor.attribute(.paragraphStyle, at: 27) as! NSParagraphStyle).firstLineHeadIndent
        #expect(titleIndent == bodyIndent + Constructs.iconSpace)
        editor.place(5)
        #expect(!editor.hidden(2) && !editor.hidden(5) && !editor.hidden(11), "the type shows under the caret")
        editor.expectBytesKept()
    }

    /// A footnote definition's `[^1]: ` hangs in the margin as a heading's markers do, so its text starts on the
    /// column's edge under the text above. `[^`, `]:` and the blank are clear until the caret comes onto its line,
    /// and then only their color changes; the label stays dim in both. Its text sets at 0.875 of the body size in ink2,
    /// on a body line.
    @Test func footnoteDefinitionsHangTheirLabel() throws {
        let text = "Text[^1] more.\n\n[^1]: The note.\n"
        let editor = Editor(text, caret: 0)
        let storage = editor.view.textStorage!
        let start = (text as NSString).range(of: "[^1]:").location
        let note = start + 6
        let ink3 = ThemeStore.shared.color(.ink3)
        let marks = [start, start + 1, start + 3, start + 4, start + 5]
        func caret(_ index: Int) -> NSRect {
            editor.view.firstRect(forCharacterRange: NSRange(location: index, length: 0), actualRange: nil)
        }
        let (edge, hung) = (caret(0).minX, caret(note))
        #expect(abs(hung.minX - edge) <= 0.5, "the note starts at \(hung.minX), the text above at \(edge)")
        let store = ThemeStore.shared
        let font = try #require(editor.attribute(.font, at: note) as? NSFont)
        let size = (0.875 * store.bodySize * 2).rounded() / 2
        #expect(font.pointSize == size && font.familyName == store.bodyFont.familyName, "the note is \(font)")
        #expect(editor.color(at: note) == store.color(.ink2), "the note's color")
        #expect(abs(hung.height - store.bodyLineHeight) <= 0.5, "the note's line is \(hung.height) pt")
        print("Footnote definition: \(font.pointSize) pt \(font.familyName ?? "") in \(editor.color(at: note) == store.color(.ink2) ? "ink2" : "ink"), line \(hung.height), from \(hung.minX - edge) at the edge")
        #expect(caret(start).minX < edge - 10, "the label's run starts at \(caret(start).minX)")
        #expect(marks.allSatisfy { editor.color(at: $0) == .clear } && editor.color(at: start + 2) == ink3)
        let baseline = try #require(editor.view.baseline(at: note))
        let before = NSAttributedString(attributedString: storage)
        editor.place(note + 2)
        let shown = caret(note)
        #expect(abs(shown.minX - hung.minX) <= 0.5 && abs(shown.minY - hung.minY) <= 0.5, "the note moved from \(hung) to \(shown)")
        #expect(try abs(#require(editor.view.baseline(at: note)) - baseline) <= 0.5, "the note's baseline moved")
        #expect(marks.allSatisfy { editor.color(at: $0) == ink3 } && editor.color(at: start + 2) == ink3)
        let keys: [NSAttributedString.Key] = [
            .font, .foregroundColor, .backgroundColor, .paragraphStyle, .underlineStyle, .strikethroughStyle, .kern, .baselineOffset,
            .dewlineMarkerFont, .dewlineBlock, .dewlineQuote, .dewlineHang, .dewlineRule, .dewlineListMarker, .dewlineSkip,
        ]
        var changed: [(key: NSAttributedString.Key, at: Int)] = []
        for offset in 0..<storage.length {
            let (old, new) = (before.attributes(at: offset, effectiveRange: nil), storage.attributes(at: offset, effectiveRange: nil))
            changed += keys.filter { old[$0] as? NSObject != new[$0] as? NSObject }.map { (key: $0, at: offset) }
        }
        #expect(changed.map(\.at) == marks && changed.allSatisfy { $0.key == .foregroundColor }, "\(changed)")
        editor.expectBytesKept()
    }

    /// The blank after a footnote reference's raised label is a body word space: it advances as the same blank does
    /// after a full stop, and the white from the label's ink to the next word's is the white a full stop leaves.
    @Test func aFootnoteReferenceKeepsAWordSpaceAfterIt() throws {
        let text = "A note sits here.[^1] The end. A stop sits here. The end.\n\n[^1]: The note.\n"
        let editor = Editor(text, caret: 0)
        let string = text as NSString
        let (label, stop) = (string.range(of: "1] The").location, string.range(of: ". The", options: .backwards).location)
        try #require(editor.hidden(label + 1), "the reference's ] is hidden")
        /// Where CoreText sets the glyph of the character at `index` on its line, and its ink's left and right edges.
        func glyph(_ index: Int) throws -> (x: CGFloat, left: CGFloat, right: CGFloat) {
            let layout = try #require(editor.view.textLayoutManager)
            let content = try #require(layout.textContentManager)
            let location = try #require(content.location(content.documentRange.location, offsetBy: index))
            layout.ensureLayout(for: NSTextRange(location: location))
            let fragment = try #require(layout.textLayoutFragment(for: location))
            let offset = index - content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            let line = try #require(fragment.textLineFragments.first { NSLocationInRange(offset, $0.characterRange) })
            var found: (x: CGFloat, left: CGFloat, right: CGFloat)?
            for run in CTLineGetGlyphRuns(CTLineCreateWithAttributedString(line.attributedString.attributedSubstring(from: line.characterRange))) as! [CTRun] {
                let count = CTRunGetGlyphCount(run)
                var (positions, indices, glyphs) = ([CGPoint](repeating: .zero, count: count), [CFIndex](repeating: 0, count: count), [CGGlyph](repeating: 0, count: count))
                CTRunGetPositions(run, CFRange(), &positions)
                CTRunGetStringIndices(run, CFRange(), &indices)
                CTRunGetGlyphs(run, CFRange(), &glyphs)
                guard let at = indices.firstIndex(of: offset - line.characterRange.location) else { continue }
                let font = (CTRunGetAttributes(run) as NSDictionary)[NSAttributedString.Key.font] as! NSFont
                var box = CGRect.zero
                CTFontGetBoundingRectsForGlyphs(font as CTFont, .horizontal, [glyphs[at]], &box, 1)
                found = (positions[at].x, positions[at].x + box.minX, positions[at].x + box.maxX)
            }
            return try #require(found, "no glyph at \(index)")
        }
        let (blank, word) = try (glyph(label + 2), glyph(label + 3))
        let (plainBlank, plainWord) = try (glyph(stop + 1), glyph(stop + 2))
        let (advance, plainAdvance) = (word.x - blank.x, plainWord.x - plainBlank.x)
        let (white, plainWhite) = try (word.left - glyph(label).right, plainWord.left - glyph(stop).right)
        print("After a footnote reference: blank \(advance) pt, white \(white) pt; after a full stop: blank \(plainAdvance) pt, white \(plainWhite) pt")
        #expect(abs(advance - plainAdvance) <= 0.5, "the blank after the reference advances \(advance), after a full stop \(plainAdvance)")
        #expect(abs(white - plainWhite) <= 0.5, "\(white) pt of white after the reference, \(plainWhite) after a full stop")
        editor.expectBytesKept()
    }

    /// A label too long for the margin shrinks its run and hangs 2 em of it, so none of it sits left of the margin, and
    /// the note sets in by the rest.
    @Test func longFootnoteLabelsHangWithinTheMargin() {
        let text = "Text[^smith2020] more.\n\n[^smith2020]: The note.\n"
        let editor = Editor(text, caret: 0)
        let start = (text as NSString).range(of: "[^smith2020]:").location
        let note = start + 14
        func caret(_ index: Int) -> NSRect {
            editor.view.firstRect(forCharacterRange: NSRange(location: index, length: 0), actualRange: nil)
        }
        let (edge, em) = (caret(0).minX, ThemeStore.shared.bodySize)
        let (run, hung) = (caret(start).minX, caret(note).minX)
        #expect(run >= edge - 2 * em - 0.5, "the label's run starts at \(run), the text above at \(edge)")
        #expect(hung > edge, "the note starts at \(hung), the text above at \(edge)")
        editor.place(start + 3)
        #expect(abs(caret(start).minX - run) <= 0.5 && abs(caret(note).minX - hung) <= 0.5, "the label moved with the caret on it")
        editor.expectBytesKept()
    }

    @Test func calloutTypesHaveGlyphsAndAliasesShareThem() {
        for glyph in CalloutGlyph.allCases {
            #expect(!glyph.paths.stroke.isEmpty || !glyph.paths.fill.isEmpty, "\(glyph)")
        }
        #expect(Constructs.look("caution").glyph == Constructs.look("warning").glyph)
        #expect(Constructs.look("cite").glyph == Constructs.look("quote").glyph)
        #expect(Constructs.look("error").glyph == Constructs.look("danger").glyph)
        #expect(Constructs.look("hint").glyph == Constructs.look("tip").glyph)
        #expect(Constructs.look("unknown").glyph == Constructs.look("note").glyph)
    }

    /// The margin above the first line, where the meta line sits, can redraw alone. TextKit 2 answers a point there with
    /// an index near the end of the text, so the redraw must stop short of the wells and quote rules below the view.
    @Test func redrawingTheTopMarginLaysOutNoTextBelowTheView() throws {
        let text = String(repeating: "```\nlet x = 1\n```\n\n> [!note] Title\n> body\n\n> quote\n\n", count: 2000)
        let editor = Editor(text, caret: 0)
        let view = editor.view
        view.styler.map.reparseNow()
        view.styler.restyleDocument()
        editor.window.layoutIfNeeded()
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        let middle = try #require(content.location(content.documentRange.location, offsetBy: (text as NSString).length / 2))
        func laidOutMidway() -> Bool {
            var state = NSTextLayoutFragment.State.none
            layout.enumerateTextLayoutFragments(from: middle) { fragment in
                state = fragment.state
                return false
            }
            return state == .layoutAvailable
        }
        #expect(!laidOutMidway())
        let margin = NSRect(x: 0, y: 0, width: view.bounds.width, height: view.textContainerOrigin.y - 1)
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: margin))
        view.cacheDisplay(in: margin, to: picture)
        #expect(!laidOutMidway())
    }

    /// Code colors go on at once only on the lines in view; the rest wait for their draw, so a long document's code
    /// makes no layout fragments below the view.
    @Test func codeColorsAtOnceOnlyTheLinesInView() async throws {
        let block = "```swift\nlet x = 1\n```\n\n"
        let editor = Editor(String(repeating: block, count: 2000), caret: 0)
        let view = editor.view
        view.styler.map.reparseNow()
        view.styler.restyleDocument()
        editor.window.layoutIfNeeded()
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        func colored(from offset: Int) -> Bool {
            var found = false
            guard let location = content.location(content.documentRange.location, offsetBy: offset) else { return false }
            layout.enumerateRenderingAttributes(from: location, reverse: false) { _, attributes, _ in
                found = attributes[.foregroundColor] != nil
                return !found
            }
            return found
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !colored(from: 0), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(colored(from: 0))
        #expect(!colored(from: 1000 * (block as NSString).length))
    }

    @Test func wikilinksShowTheAliasOrTheName() {
        let text = "See [[Note|the alias]] and [[Other#Part]] now\n"
        let editor = Editor(text, caret: 0)
        #expect((4..<11).allSatisfy { editor.hidden($0) })
        #expect(editor.hidden(20) && editor.hidden(21))
        #expect(editor.color(at: 12) == ThemeStore.shared.color(.ink))
        #expect(editor.attribute(.underlineStyle, at: 12) as? Int == NSUnderlineStyle.single.rawValue)
        #expect(editor.hidden(27) && !editor.hidden(29))
        #expect(editor.color(at: 29) == ThemeStore.shared.color(.ink))
        let targets = editor.spans(.wikiLink).map { editor.view.wikilinkTarget(of: $0) }
        #expect(targets == ["Note", "Other#Part"])
        editor.place(12)
        #expect(!editor.hidden(4) && !editor.hidden(20))
        editor.expectBytesKept()
    }

    @Test func noteEmbedsAreLinksAndImageEmbedsArePictures() async throws {
        let folder = try RenderedBlockTests.imageFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "Above ![[Some note]] here\n\n![[\(RenderedBlockTests.picturePath)]]\n\nBelow\n"
        let editor = Editor(text, caret: 0, folder: folder)
        #expect(editor.hidden(6) && editor.hidden(8))
        #expect(editor.color(at: 10) == ThemeStore.shared.color(.ink))
        #expect(editor.view.wikilinkTarget(of: editor.spans(.embed)[0]) == "Some note")
        let start = 27
        let deadline = ContinuousClock.now + .seconds(5)
        while editor.picture(at: start) == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let picture = try #require(editor.picture(at: start))
        #expect(picture.size.width > 0)
        editor.place(start + 4)
        #expect(editor.attribute(.dewlineBlock, at: start) == nil, "the source shows under the caret")
        editor.expectBytesKept()
    }

    @Test func frontMatterFoldsToOneLineAndUnfoldsUnderTheCaret() {
        let text = "---\ntitle: A\ntags:\n  - b\n# note\n---\n\nBody\n"
        let body = (text as NSString).range(of: "Body").location
        let editor = Editor(text, caret: body)
        #expect(editor.summary(at: 0) == "Front matter · 2 fields")
        #expect(editor.isCollapsed(5))
        #expect(editor.hidden(5))
        editor.place(6)
        #expect(editor.attribute(.dewlineBlock, at: 0) == nil && editor.attribute(.dewlineBlock, at: 5) == nil, "unfolded")
        #expect(!editor.hidden(5))
        editor.place(body)
        #expect(editor.summary(at: 0) == "Front matter · 2 fields", "folded again")
        editor.expectBytesKept()
    }

    @Test func linkDestinationsComeFromTheLinkOrItsDefinition() {
        let text = "[a](other.md#Sec) and [b][ref] and <https://example.com/x>\n\n[ref]: <https://example.com> \"T\"\n"
        let editor = Editor(text, caret: 0)
        let destinations: [String?] = editor.spans(.link).map { editor.view.destination(of: $0) }
        #expect(destinations == ["other.md#Sec", "https://example.com", "https://example.com/x"])
    }

    @Test func headingJumpsIgnoreCase() {
        let text = "# Top\n\nText\n\n## Second part\n"
        let editor = Editor(text, caret: 0)
        #expect(editor.view.jump(toHeading: "second PART"))
        #expect(editor.view.selectedRange().location == 13)
        #expect(!editor.view.jump(toHeading: "Nowhere"))
    }
}

struct LinkTargetTests {
    /// A folder holding `Note.md`, `sub/Note.md` and `sub/Deep Dive.md`.
    static func notes() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dewline-notes-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder.appending(path: "sub"), withIntermediateDirectories: true)
        for path in ["Note.md", "sub/Note.md", "sub/Deep Dive.md"] {
            try Data("# Part\n".utf8).write(to: folder.appending(path: path))
        }
        return folder
    }

    @Test func wikilinksResolveByNameIgnoringCaseAndExtension() throws {
        let folder = try Self.notes()
        defer { try? FileManager.default.removeItem(at: folder) }
        let note = folder.appending(path: "Note.md")
        #expect(Links.target(ofWikilink: "note", in: folder) == .note(note, heading: nil))
        #expect(Links.target(ofWikilink: "NOTE.md", in: folder) == .note(note, heading: nil))
        #expect(Links.target(ofWikilink: "Note#Part", in: folder) == .note(note, heading: "Part"))
        #expect(Links.target(ofWikilink: "deep dive", in: folder) == .note(folder.appending(path: "sub/Deep Dive.md"), heading: nil))
        #expect(Links.target(ofWikilink: "sub/note", in: folder) == .note(folder.appending(path: "sub/Note.md"), heading: nil))
        #expect(Links.target(ofWikilink: "#Part", in: folder) == .heading("Part"))
    }

    @Test func aMissingWikilinkTargetsANewNoteInTheFolder() throws {
        let folder = try Self.notes()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(Links.target(ofWikilink: "Fresh Idea", in: folder) == .missing(folder.appending(path: "Fresh Idea.md")))
        #expect(Links.target(ofWikilink: "fresh.md", in: folder) == .missing(folder.appending(path: "fresh.md")))
        #expect(Links.target(ofWikilink: "../escape", in: folder) == .refused)
        #expect(Links.target(ofWikilink: "/etc/hosts", in: folder) == .refused)
        #expect(Links.target(ofWikilink: "note", in: nil) == .refused)
    }

    @Test func linksOpenOnlyWebAddressesAndNotes() throws {
        let folder = try Self.notes()
        defer { try? FileManager.default.removeItem(at: folder) }
        for refused in [
            "javascript:alert(1)", "JavaScript:alert(1)", " java\tscript:alert(1)", "java\nscript:alert(1)", "data:text/html,<b>x</b>",
            "file:///etc/passwd", "FILE:///etc/hosts", "vbscript:x", "/etc/notes.md", "~/notes.md", "picture.png", "ftp://example.com",
        ] {
            #expect(Links.target(of: refused, from: folder) == .refused, "\(refused.debugDescription)")
        }
        #expect(Links.target(of: "https://example.com/a", from: folder) == .web(URL(string: "https://example.com/a")!))
        #expect(Links.target(of: "HTTP://example.com", from: nil) == .web(URL(string: "HTTP://example.com")!))
        #expect(Links.target(of: "mailto:a@example.com", from: nil) == .web(URL(string: "mailto:a@example.com")!))
        #expect(Links.target(of: "Note.md#Part", from: folder) == .note(folder.appending(path: "Note.md"), heading: "Part"))
        #expect(Links.target(of: "sub/Deep%20Dive.md", from: folder) == .note(folder.appending(path: "sub/Deep Dive.md"), heading: nil))
        #expect(Links.target(of: "Later.md", from: folder) == .missing(folder.appending(path: "Later.md")))
        #expect(Links.target(of: "#Part", from: nil) == .heading("Part"))
    }
}
