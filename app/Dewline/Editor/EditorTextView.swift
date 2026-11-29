import AppKit

/// The markdown editor: hides syntax through `MarkdownStyler` and defers styling while an input method composes.
final class EditorTextView: CaretTextView {
    let styler = MarkdownStyler()
    /// The change engine's marks, painted under the text.
    let marks = ChangeMarks()
    /// Your edits' undo history, which landings move instead of clearing.
    lazy var history = UndoHistory(undoManager: styler.undoManager)
    private let fragments = Fragments()
    private var composing = false
    private var toggleWaits = false
    private var held: (anchor: Int, offset: CGFloat)?
    /// The line the last `hold` placed and the offset it aimed that line's baseline at.
    private(set) var aimed: (anchor: Int, offset: CGFloat)?
    private weak var snapshot: NSView?
    /// When the last toggle committed its first frame and started the fade.
    private(set) var fadeStarted: ContinuousClock.Instant?
    /// Where images in the document resolve from, and where pasted images go; nil until the document is saved.
    var documentFolder: URL?
    /// Pixels per point of the note's images: the window's, or 2 before the view is in one.
    private(set) var pictureScale: CGFloat = 2
    /// Vim's keys, while Vim mode is on.
    var vim: VimEngine? {
        didSet {
            vimStatus?.isHidden = vim == nil
            vimDidRun()
        }
    }
    private var vimStatus: NSTextField?
    /// The foldable block under the pointer, by its location.
    private(set) var hoveredFold: Int?
    /// The hovered code block's language and Copy button.
    let codeBar = CodeBar()
    private var centering = false
    /// A live resize changed the column, and the tables fit it when the resize ends.
    private var refitWaits = false
    /// Focus dims every block but the caret's.
    var focusMode = false {
        didSet { updateFocus() }
    }
    /// The caret's block while Focus is on; the rendering attributes' validator dims the text outside it.
    private(set) var focusRange: NSRange?
    /// Typewriter keeps the caret's line in the middle of the view.
    var typewriterMode = false {
        didSet {
            fitColumn(to: frame.width)
            centerCaretSoon()
        }
    }
    /// Where wikilinks resolve: the window's folder, else the document's.
    var noteFolder: URL?
    /// The notes `[[` offers, listed when it opens.
    var wikilinkNames: [String] = []
    /// Opens a note a link points to, at a heading.
    var openNote: ((URL, String?) -> Void)?
    /// Runs Find in Files for a tag; a window without a folder has none, and Cmd-clicking a tag beeps.
    var findInFiles: ((String) -> Void)?
    var footnotePopover: NSPopover?
    /// Counts the storage's character edits; the change engine stamps landings and saves with it.
    private(set) var version: UInt64 = 0
    /// Called after each character edit with its range and change in length.
    var edited: ((NSRange, Int) -> Void)?
    /// Called when a composition or a Writing Tools session ends.
    var inputEnded: (() -> Void)?
    /// The mono line over the text, in `ink3`, such as the file's path and word count; nil leaves the room to the text.
    var metaLine: String? {
        didSet {
            guard metaLine != oldValue else { return }
            if metaLine != nil, meta == nil {
                let label = NSTextField(labelWithString: "")
                label.font = Chrome.mono(11.5)
                label.lineBreakMode = .byTruncatingMiddle
                addSubview(label)
                meta = label
            }
            meta?.stringValue = metaLine ?? ""
            meta?.isHidden = metaLine == nil
            if (metaLine == nil) != (oldValue == nil) { fitColumn(to: frame.width) }
            placeMeta()
        }
    }
    private var meta: NSTextField?
    /// What Tab inserts in a code file, its own indentation; nil in a note, or a code file that indents nothing yet.
    private var codeIndent: String?
    /// The room the meta line takes over the text.
    private static let metaRoom: CGFloat = 36

    var defersStyling: Bool {
        composing || hasMarkedText()
    }

    // The root of the TextKit object graph, which a text view built on a given container does not retain.
    private let content: NSObject

    init() {
        let container = MeasureContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        let layout = NSTextLayoutManager()
        layout.textContainer = container
        let storage = NSTextContentStorage()
        storage.addTextLayoutManager(layout)
        content = storage
        super.init(frame: .zero, textContainer: container)
        textLayoutManager?.delegate = fragments
        styler.textView = self
        styler.blocks.textView = self
        styler.highlights.textView = self
        styler.math.textView = self
        textLayoutManager?.renderingAttributesValidator = { [weak self] layout, fragment in
            MainActor.assumeIsolated { self?.styler.highlights.validate(layout, fragment) }
        }
        history.textView = self
        delegate = styler
        textStorage?.delegate = styler
        isRichText = false
        // The history records edits itself, so a landing can move them.
        allowsUndo = false
        isAutomaticTextReplacementEnabled = false
        usesFindBar = true
        marks.textView = self
        marks.autoresizingMask = [.width, .height]
        marks.wantsLayer = true
        addSubview(marks, positioned: .below, relativeTo: nil)
        addSubview(codeBar)
        applyTheme()
        // The product's own name is not a misspelling, in any document.
        for word in ["Dewline", "dewline"] {
            NSSpellChecker.shared.ignoreWord(word, inSpellDocumentWithTag: spellCheckerDocumentTag)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(themeDidChange(_:)), name: ThemeStore.didChange, object: ThemeStore.shared)
        NotificationCenter.default.addObserver(self, selector: #selector(willSwitchToTextKit1(_:)), name: NSTextView.willSwitchToNSLayoutManagerNotification, object: self)
    }

    required init?(coder: NSCoder) {
        fatalError("EditorTextView is built in code")
    }

    static func scrollView() -> NSScrollView {
        let textView = EditorTextView()
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        let rail = Rail()
        scrollView.verticalScroller = rail
        scrollView.backgroundColor = textView.backgroundColor
        scrollView.documentView = textView
        rail.labels.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(rail.labels)
        NSLayoutConstraint.activate([
            rail.labels.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            rail.labels.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            rail.labels.topAnchor.constraint(equalTo: scrollView.topAnchor),
            rail.labels.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
        ])
        rail.attach(textView)
        textView.showLineNumbers(textView.styler.showsSource)
        let status = NSTextField(labelWithString: "")
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        status.textColor = ThemeStore.shared.color(.ink2)
        status.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(status)
        NSLayoutConstraint.activate([
            status.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: -16),
            status.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: -8),
        ])
        status.isHidden = textView.vim == nil
        textView.vimStatus = status
        textView.vimDidRun()
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = .width
        return scrollView
    }

    /// Shows a code file in `language`, before its text arrives: no Markdown, every line on one line with a number,
    /// the view scrolling sideways, and no smart punctuation or spelling. Tab inserts `indent` when given.
    func showCode(_ language: String, indent: String?) {
        styler.code = language
        codeIndent = indent
        smartInsertDeleteEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isHorizontallyResizable = true
        textContainer?.widthTracksTextView = false
        (textContainer as? MeasureContainer)?.prose = .greatestFiniteMagnitude
        textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        enclosingScrollView?.hasHorizontalScroller = true
        showLineNumbers(true)
        applyTheme()
    }

    /// Line numbers left of the text, in a code file and in Source mode.
    private func showLineNumbers(_ shown: Bool) {
        guard let scrollView = enclosingScrollView, shown != scrollView.hasVerticalRuler else { return }
        if shown { scrollView.verticalRulerView = LineNumbers(textView: self, in: scrollView) }
        scrollView.hasVerticalRuler = shown
        scrollView.rulersVisible = shown
        // A ruler put away stops counting lines.
        if !shown { scrollView.verticalRulerView = nil }
    }

    /// Paper, selection and typing attributes from the theme, and the column at its measure.
    private func applyTheme() {
        let store = ThemeStore.shared
        backgroundColor = store.color(.paper)
        enclosingScrollView?.backgroundColor = backgroundColor
        selectedTextAttributes = [.backgroundColor: store.color(.selection)]
        typingAttributes = styler.baseAttributes
        vimStatus?.textColor = store.color(.ink2)
        meta?.textColor = store.color(.ink3)
        let prose = styler.code == nil
        isAutomaticQuoteSubstitutionEnabled = prose && store.smartPunctuation
        isAutomaticDashSubstitutionEnabled = prose && store.smartPunctuation
        if isContinuousSpellCheckingEnabled != (prose && store.spellCheck) { isContinuousSpellCheckingEnabled = prose && store.spellCheck }
        fitColumn(to: frame.width)
        if store.vimMode != (vim != nil) { vim = store.vimMode ? VimEngine() : nil }
        updateFocus()
    }

    @objc private func themeDidChange(_ notification: Notification) {
        applyTheme()
        styler.restyleDocument()
        styler.highlights.recolor()
    }

    /// Colors the code lines a viewport layout adds after their spans arrived, and dims the lines outside Focus, which
    /// TextKit 2 validates no rendering attributes for.
    override func textViewportLayoutControllerDidLayout(_ textViewportLayoutController: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(textViewportLayoutController)
        styler.highlights.validateViewport()
    }

    /// Live draws its bullets, boxes, rules and hangs in TextKit 2's layout fragments, which a switch to TextKit 1 drops;
    /// Source is attributes alone, so the note shows its source instead.
    @objc private func willSwitchToTextKit1(_ notification: Notification) {
        guard !styler.showsSource else { return }
        styler.toggleSource(restyling: NSRange(location: 0, length: textStorage!.length))
    }

    override var string: String {
        didSet { redrawViewport() }
    }

    /// The container sits at its inset. TextKit 2 would move it right by what hangs left of it, a heading's markers or a
    /// wide table, which the margin already holds.
    override var textContainerOrigin: NSPoint {
        NSPoint(x: textContainerInset.width, y: super.textContainerOrigin.y)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        guard let window else { return }
        center.addObserver(self, selector: #selector(redrawViewport), name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }

    /// A note opened while its window is behind can lay its viewport out at TextKit 2's estimates and leave lines
    /// undrawn until a resize; laying the viewport out again after a load and as the window shows draws every line.
    @objc private func redrawViewport() {
        textLayoutManager?.textViewportLayoutController.layoutViewport()
        needsDisplay = true
    }

    /// Rendered diagrams and math take the colors of the appearance they were drawn in.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        styler.restyleDocument()
    }

    /// A window moved to a screen of another scale draws its pictures again at that scale.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor, scale != pictureScale else { return }
        pictureScale = scale
        styler.restyleDocument()
    }

    override func setFrameSize(_ newSize: NSSize) {
        // A folded stamp under the note's last block hangs below the text.
        super.setFrameSize(NSSize(width: newSize.width, height: max(newSize.height, marks.reach)))
        // The column fits the width the frame has now. Fitted before, its new container would reach NSTextView under
        // the old frame, which sizes itself again at the old width and fits the column back to that.
        if fitColumn(to: frame.width) { refitTables() }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        if refitWaits { refitTables() }
    }

    /// Fits each table to the column again and lays the viewport out, which a restyle inside a frame change leaves
    /// without fragments to draw; a live resize waits until it ends.
    private func refitTables() {
        refitWaits = inLiveResize
        guard !inLiveResize, styler.code == nil, !styler.showsSource else { return }
        for range in styler.tables.ranges { styler.restyleNow(range) }
        redrawViewport()
    }

    /// Centers the column at the measure, with margins of at least 32 pt; a narrower view fills. Code blocks and tables
    /// wider than the column start at its edge and run right to the container's edge, 32 pt from the pane's right edge.
    /// A code block wider than that room wraps in it; a table wraps its columns in that room, and starts at the pane's
    /// margin only when its narrowest columns do not fit there.
    /// Typewriter lets the first and last lines scroll to the middle. Source mode's line numbers take the margin's left,
    /// and the text keeps its x. Returns whether the column or the room beside it changed.
    @discardableResult private func fitColumn(to width: CGFloat) -> Bool {
        // Code starts at the line numbers, room left for the margin rules of changes.
        if styler.code != nil {
            if textContainerInset != NSSize(width: 24, height: 16) { textContainerInset = NSSize(width: 24, height: 16) }
            return false
        }
        let padding = textContainer?.lineFragmentPadding ?? 0
        let ruler = enclosingScrollView.map { $0.rulersVisible ? $0.verticalRulerView?.ruleThickness ?? 0 : 0 } ?? 0
        // The rail's width is kept out of the centering whether or not it takes the view's, overlay or legacy, so the
        // column stays put when the rail shows.
        let room = min(width + ruler, (enclosingScrollView?.frame.width ?? width) - Rail.width)
        let margin = max(32, ((room - ThemeStore.shared.measure) / 2 - padding).rounded(.down))
        let top: CGFloat = metaLine == nil ? 24 : 24 + Self.metaRoom
        let height = typewriterMode ? max(top, ((enclosingScrollView?.contentView.bounds.height ?? 0) / 2).rounded()) : top
        let inset = NSSize(width: max(margin - ruler, 0), height: height)
        if textContainerInset != inset { textContainerInset = inset }
        defer { placeMeta() }
        guard let container = textContainer as? MeasureContainer else { return false }
        let prose = max(room - 2 * margin, 0)
        let wide = max(width - margin - 32, prose)
        let bleed = max(min(margin + padding - 32, wide - prose), 0)
        let changed = container.prose != prose || container.size.width != wide || styler.tables.bleed != bleed
        styler.tables.prose = prose - 2 * padding
        styler.tables.bleed = bleed
        guard changed else { return false }
        container.prose = prose
        container.size = NSSize(width: wide, height: .greatestFiniteMagnitude)
        return true
    }

    /// The meta line sits over the column's first line, as wide as the column.
    private func placeMeta() {
        guard let meta, metaLine != nil else { return }
        let padding = textContainer?.lineFragmentPadding ?? 0
        let size = meta.fittingSize
        let width = max((textContainer?.column ?? 0) - 2 * padding, 0)
        meta.frame = NSRect(x: textContainerInset.width + padding, y: textContainerInset.height - Self.metaRoom + 4, width: min(size.width, width), height: size.height)
    }

    /// Draws the fold disclosures, code wells, callouts, each quote's rule at the column's left edge (a callout's well
    /// stands alone), thematic breaks' rules, and inline math.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        drawDisclosures(in: rect)
        let storage = textStorage!
        guard !styler.showsSource, storage.length > 0, let window else { return }
        let first = characterIndexForInsertion(at: NSPoint(x: rect.minX, y: max(rect.minY, textContainerOrigin.y)))
        let last = characterIndexForInsertion(at: NSPoint(x: rect.maxX, y: max(rect.maxY, textContainerOrigin.y)))
        let visible = storage.mutableString.paragraphRange(for: NSRange(location: min(first, last), length: abs(last - first)))
        func line(at index: Int) -> NSRect {
            convert(window.convertFromScreen(firstRect(forCharacterRange: NSRange(location: index, length: 0), actualRange: nil)), from: nil)
        }
        drawCodeWells(in: visible, line: line(at:))
        drawCodeChips(in: visible)
        drawCallouts(in: visible, line: line(at:))
        ThemeStore.shared.color(.quoteRule).setFill()
        storage.enumerateAttribute(.dewlineQuote, in: visible) { value, range, _ in
            guard value != nil, storage.attribute(.dewlineCallout, at: range.location, effectiveRange: nil) == nil else { return }
            let top = line(at: range.location)
            let bottom = line(at: max(NSMaxRange(range) - 1, range.location))
            NSRect(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0), y: top.minY, width: 2, height: bottom.maxY - top.minY).fill()
        }
        for rule in rules(in: visible, line: line(at:)) { rule.fill() }
        drawInlineMath(in: visible, line: line(at:))
    }

    /// The rule of each thematic break in `visible` that a fold doesn't hide.
    func rules(in visible: NSRange, line: (Int) -> NSRect) -> [NSRect] {
        let storage = textStorage!
        var rules: [NSRect] = []
        storage.enumerateAttribute(.dewlineRule, in: visible) { value, range, _ in
            guard value != nil else { return }
            var at = range.location
            while at < NSMaxRange(range) {
                if !collapsed(at: at) { rules.append(rule(on: line(at))) }
                at = NSMaxRange(storage.mutableString.paragraphRange(for: NSRange(location: at, length: 0)))
            }
        }
        return rules
    }

    /// Whether the line at `index` is collapsed: folded, or hidden in a rendered block.
    func collapsed(at index: Int) -> Bool {
        guard case .collapsed? = (textStorage!.attribute(.dewlineBlock, at: index, effectiveRange: nil) as? BlockLine)?.role else { return false }
        return true
    }

    /// A thematic break's rule on its line: 1 pt, 4 em wide, centered on the column at the line's middle.
    func rule(on line: NSRect) -> NSRect {
        let padding = textContainer?.lineFragmentPadding ?? 0
        let width = 4 * ThemeStore.shared.bodySize
        let column = (textContainer?.column ?? 0) - 2 * padding
        return NSRect(x: textContainerOrigin.x + padding + (column - width) / 2, y: line.midY - 0.5, width: width, height: 1)
    }

    /// Fills a rounded chip behind each code span in `visible`, line by line, under the change marks so a change's
    /// wash and underline run on across it; a `dewline:` link alone in its paragraph gets a button, the accent at 14%
    /// with a 6 pt radius, over the room its kerning leaves each side.
    private func drawCodeChips(in visible: NSRange) {
        let accent = ThemeStore.shared.color(.accent)
        for (chip, button) in codeChips(in: visible) {
            (button ? accent.withAlphaComponent(0.14) : ThemeStore.shared.color(.codeBackground)).setFill()
            NSBezierPath(roundedRect: chip, xRadius: button ? 6 : 3, yRadius: button ? 6 : 3).fill()
        }
    }

    /// The chips `drawCodeChips` fills in `visible`, line by line, in the view. A code span's chip runs `chipPad` past
    /// the glyphs that show, from 1 pt over the code's ascender to 1 pt under its descender; hidden, its backticks are
    /// kerned to make room for it. A caret after a kerned character stands in the middle of its kern, so a hidden
    /// span's chip starts `chipPad` left of its code's first glyph, half its last opening backtick's kern past the caret
    /// at its code, and runs to its code's end and `chipPad` on, whatever kern the character before the span takes.
    func codeChips(in visible: NSRange) -> [(rect: NSRect, button: Bool)] {
        let storage = textStorage!
        let text = storage.mutableString
        guard let layout = textLayoutManager, let content = layout.textContentManager else { return [] }
        var chips: [(rect: NSRect, button: Bool)] = []
        storage.enumerateAttribute(.dewlineCodeChip, in: visible) { value, range, _ in
            guard value != nil, !collapsed(at: range.location) else { return }
            let button = value as? String == LinkCards.button
            var code = range
            while !button, code.length > 0, text.character(at: NSMaxRange(code) - 1) == 0x60 { code.length -= 1 }
            let hidden = !button && (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)?.pointSize ?? 0 < 1
            var drawn = range
            var opening: CGFloat = 0
            if hidden {
                drawn = code
                while drawn.length > 0, text.character(at: drawn.location) == 0x60 {
                    opening = storage.attribute(.kern, at: drawn.location, effectiveRange: nil) as? CGFloat ?? 0
                    drawn = NSRange(location: drawn.location + 1, length: drawn.length - 1)
                }
            }
            guard code.length > 0, drawn.length > 0, let font = storage.attribute(.font, at: NSMaxRange(code) - 1, effectiveRange: nil) as? NSFont,
                let start = content.location(content.documentRange.location, offsetBy: drawn.location),
                let end = content.location(start, offsetBy: drawn.length), let segments = NSTextRange(location: start, end: end)
            else { return }
            let pad = MarkdownStyler.chipPad
            var first = true
            layout.enumerateTextSegments(in: segments, type: .standard, options: []) { _, frame, baseline, _ in
                guard frame.width >= 0.5 else { return true }
                let (left, right, rise): (CGFloat, CGFloat, CGFloat) = button ? (LinkCards.buttonPad, 0, 5) : (first && hidden ? pad - opening / 2 : pad, pad, 1)
                first = false
                let chip = NSRect(
                    x: frame.minX - left, y: frame.minY + baseline - font.ascender - rise, width: frame.width + left + right,
                    height: font.ascender - font.descender + 2 * rise
                )
                chips.append((chip.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y), button))
                return true
            }
        }
        return chips
    }

    /// The text's children plus one image per rendered block, labeled with its source, one checkbox per task box, and
    /// the change stamp, removed text and conflict cards over the text.
    override func accessibilityChildren() -> [Any]? {
        var children = (super.accessibilityChildren() ?? []) + subviews.filter { ($0 is ChangeStamp || $0 is Hanging) && !$0.isHidden }
        let storage = textStorage!
        storage.enumerateAttribute(.dewlineBlock, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            switch (value as? BlockLine)?.role {
            case .picture(let picture, let label)?:
                let line = firstRect(forCharacterRange: NSRange(location: range.location, length: 0), actualRange: nil)
                let x = line.minX + picture.x(in: textContainer?.column ?? 0)
                // The block's frame, as its fragment lays it out: from the space above it to the picture's foot.
                let above = (storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacingBefore ?? 0
                let frame = NSRect(x: x, y: line.maxY - picture.size.height, width: picture.size.width, height: picture.size.height + above)
                children.append(NSAccessibilityElement.element(withRole: .image, frame: frame, label: label, parent: self))
            case .task(let task)?:
                let box = range.location + task.at
                let frame = firstRect(forCharacterRange: NSRange(location: box, length: 3), actualRange: nil)
                children.append(TaskBoxElement(frame: frame, label: task.label, checked: task.checked, parent: self) { [weak self] in
                    self?.toggleTask(at: box + 1)
                })
            default:
                break
            }
        }
        return children
    }

    /// With Vim on, keys outside insert mode go to Vim and never to the input method; marked text keeps its keys.
    override func keyDown(with event: NSEvent) {
        // ⌘↩ is Keep Change; with no change to keep it does nothing rather than break the line.
        if event.modifierFlags.contains(.command), [36, 76].contains(event.keyCode) { return }
        guard let vim, !hasMarkedText(), !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
        let key = Self.vimKey(event)
        if vim.mode == .insert, key != "<Esc>" { return super.keyDown(with: event) }
        if let key { vim.handle(key, in: self) }
        vimDidRun()
    }

    private static func vimKey(_ event: NSEvent) -> String? {
        switch event.keyCode {
        case 53: return "<Esc>"
        case 36, 76: return "<CR>"
        case 51: return "<BS>"
        case 123: return "<Left>"
        case 124: return "<Right>"
        case 125: return "<Down>"
        case 126: return "<Up>"
        default: break
        }
        if event.modifierFlags.contains(.control) {
            switch event.charactersIgnoringModifiers {
            case "r": return "<C-r>"
            case "[": return "<Esc>"
            default: return nil
            }
        }
        guard let characters = event.characters, characters.count == 1, let scalar = characters.unicodeScalars.first,
            scalar.value >= 32, scalar.value != 127, !(0xF700...0xF8FF).contains(scalar.value)
        else { return nil }
        return characters
    }

    func vimDidRun() {
        blockCaret = vim?.mode == .normal
        vimStatus?.stringValue = vim?.status ?? ""
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        // A composition is one undo entry, from its first marked text to its commit.
        if !hasMarkedText() { history.breakCoalescing() }
        composing = true
        history.composing = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        composing = false
        if !hasMarkedText() { compositionEnded() }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let commits = hasMarkedText()
        composing = commits
        history.typing = true
        super.insertText(string, replacementRange: replacementRange)
        history.typing = false
        composing = false
        if commits { compositionEnded() }
        completeWikilink(after: string)
    }

    override func unmarkText() {
        composing = true
        super.unmarkText()
        composing = false
        compositionEnded()
    }

    /// Keys that edit, such as Delete, coalesce with typing.
    override func doCommand(by selector: Selector) {
        let before = version
        history.typing = true
        super.doCommand(by: selector)
        history.typing = false
        // A key that moves the caret ends the typing.
        if version == before { history.breakCoalescing() }
    }

    override func breakUndoCoalescing() {
        super.breakUndoCoalescing()
        history.breakCoalescing()
    }

    override func cut(_ sender: Any?) {
        history.perform("Cut") { super.cut(sender) }
    }

    override func paste(_ sender: Any?) {
        history.perform("Paste") {
            if styler.code != nil || !pasteHTMLAsMarkdown(from: .general) { super.paste(sender) }
        }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        history.perform("Paste") { super.pasteAsPlainText(sender) }
    }

    override func layout() {
        super.layout()
        let painted = marks.painted
        marks.layoutIfDirty()
        // A change inside hidden markers shows them, after the layout that painted it.
        guard marks.painted != painted else { return }
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.defersStyling else { return }
                self.styler.updateReveal()
            }
        }
    }

    /// The change Keep Change and Revert Change decide: the one under the caret, else the one the stamp shows.
    var changeToDecide: UInt64? {
        marks.changeAtCaret ?? marks.stamped
    }

    /// Cmd-Return.
    @objc func keepChange(_ sender: Any?) {
        if let id = changeToDecide { decide(id, keep: true) }
    }

    /// Option-Cmd-Delete.
    @objc func revertChange(_ sender: Any?) {
        if let id = changeToDecide { decide(id, keep: false) }
    }

    /// Keeps or reverts the one change, then moves to the next one waiting.
    func decide(_ id: UInt64, keep: Bool) {
        guard let live = marks.live, let at = live.changes[id]?.range.location else { return }
        live.decide([id], keep: keep)
        if live.changes[id] == nil { Review.step(from: self, forward: true, at: at) }
    }

    /// Keep and Revert for the change at the caret, as VoiceOver custom actions.
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let id = changeToDecide, let change = marks.live?.changes[id] else { return super.accessibilityCustomActions() }
        let writer = MarkWriter(change.origin).possessive
        return (super.accessibilityCustomActions() ?? []) + [
            NSAccessibilityCustomAction(name: "Keep \(writer) change") { [weak self] in
                MainActor.assumeIsolated { self?.keepChange(nil) }
                return true
            },
            NSAccessibilityCustomAction(name: "Revert \(writer) change") { [weak self] in
                MainActor.assumeIsolated { self?.revertChange(nil) }
                return true
            },
        ]
    }

    /// Shift-Cmd-Return: keeps every marked change in this file.
    @objc func keepAllChanges(_ sender: Any?) {
        marks.live?.decideAll(keep: true)
    }

    /// Option-Shift-Cmd-Delete: reverts every marked change in this file.
    @objc func revertAllChanges(_ sender: Any?) {
        marks.live?.decideAll(keep: false)
    }

    /// Control-Cmd-Down.
    @objc func nextChange(_ sender: Any?) {
        Review.step(from: self, forward: true)
    }

    /// Control-Cmd-Up.
    @objc func previousChange(_ sender: Any?) {
        Review.step(from: self, forward: false)
    }

    func storageDidEdit(_ range: NSRange, delta: Int) {
        version += 1
        history.didEdit(range, delta: delta)
        edited?(range, delta)
    }

    private func compositionEnded() {
        history.composing = false
        history.breakCoalescing()
        styler.flush()
        inputEnded?()
        if toggleWaits {
            toggleWaits = false
            toggleSource(nil)
        }
    }

    /// Switches between the rendered document and its source, holding the caret's line (or the first visible line) in place.
    @objc func toggleSource(_ sender: Any?) {
        // A code file has no rendering to switch from.
        guard styler.code == nil else { return }
        guard !defersStyling else {
            toggleWaits.toggle()
            return
        }
        snapshot?.removeFromSuperview()
        let storage = textStorage!
        let visible = visibleRect
        // TextKit 2 answers a point in the top inset with an index near the end of the text, so probes stay below the inset.
        func index(_ x: CGFloat, _ y: CGFloat) -> Int {
            characterIndexForInsertion(at: NSPoint(x: x, y: max(y, textContainerOrigin.y)))
        }
        let first = index(visible.minX, visible.minY)
        let last = index(visible.maxX, visible.maxY)
        let caret = selectedRange().location
        let anchor = min(first <= caret && caret <= last ? caret : first, storage.length - 1)
        var offset = baseline(at: anchor).map { $0 - visible.minY }
        // The clip view snaps each landing to the pixel grid, so a line left where the last toggle put it aims for that toggle's offset.
        if let held, let measured = offset, held.anchor == anchor, abs(held.offset - measured) <= 0.5 {
            offset = held.offset
        }
        held = offset.map { (anchor, $0) }
        // The line numbers come and go after the anchor is read and before the picture, so the fade doesn't stretch it.
        showLineNumbers(!styler.showsSource)

        let caretView = subviews.first { $0 is NSTextInsertionIndicator }
        let caretWasHidden = caretView?.isHidden ?? true
        caretView?.isHidden = true
        let picture = bitmapImageRepForCachingDisplay(in: visibleRect)
        if let picture { cacheDisplay(in: visibleRect, to: picture) }
        caretView?.isHidden = caretWasHidden

        // The visible text and as much again on either side change first, so the fade starts before the rest restyles. TextKit 2
        // has no index for a point outside its laid-out viewport, so the margin counts characters, not points.
        let margin = max(last - first, 0)
        let lower = max(first - margin, 0)
        let upper = min(max(first, last) + margin, storage.length)
        styler.toggleSource(restyling: NSRange(location: lower, length: upper - lower))
        if let offset { hold(anchor, at: offset) }
        if let picture {
            let cover = Snapshot(frame: visibleRect)
            cover.wantsLayer = true
            cover.layer?.contents = picture.cgImage
            if let caretView { addSubview(cover, positioned: .below, relativeTo: caretView) } else { addSubview(cover) }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = Motion.current == .off ? 0.15 : 0.3
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { MainActor.assumeIsolated { cover.removeFromSuperview() } }
            cover.layer?.opacity = 0
            cover.layer?.add(fade, forKey: nil)
            CATransaction.commit()
            snapshot = cover
        }
        window?.layoutIfNeeded()
        window?.displayIfNeeded()
        CATransaction.flush()
        fadeStarted = .now

        styler.restyleDocument()
        if let offset { hold(anchor, at: offset) }
        snapshot?.frame = visibleRect
        // Typing attributes follow the selection only when it moves, and marked text draws with them before any restyle.
        let neighbor = storage.length > 0 ? storage.attributes(at: max(caret - 1, 0), effectiveRange: nil) : styler.baseAttributes
        for key in [NSAttributedString.Key.font, .foregroundColor, .paragraphStyle] {
            typingAttributes[key] = neighbor[key]
        }
        typeInTheCaretsLine()
    }

    /// A caret on an empty line, or at the end of the note, types in the body's font and color on the line typing there
    /// makes, and one at a paragraph's start in that paragraph's style rather than the line's above, so neither the first
    /// character nor marked text moves anything.
    private func typeInTheCaretsLine() {
        let caret = selectedRange()
        let storage = textStorage!
        let text = storage.mutableString
        guard caret.length == 0, styler.code == nil, !styler.showsSource else { return }
        var attributes = typingAttributes
        if let style = styler.freshStyle(at: caret.location) {
            let base = styler.baseAttributes
            attributes[.font] = base[.font]
            attributes[.foregroundColor] = base[.foregroundColor]
            attributes[.paragraphStyle] = style
        } else if caret.location > 0, caret.location < text.length, [0x0A, 0x0D].contains(text.character(at: caret.location - 1)) {
            attributes[.paragraphStyle] = storage.attribute(.paragraphStyle, at: caret.location, effectiveRange: nil)
        } else {
            return
        }
        typingAttributes = attributes
        // The line after the note's last line break takes its height from the typing attributes when the paragraph
        // before it lays out again.
        let length = text.length
        guard caret.location == length, length > 0, let layout = textLayoutManager, let content = layout.textContentManager,
            let last = content.location(content.documentRange.location, offsetBy: length - 1),
            let range = NSTextRange(location: last, end: content.documentRange.endLocation)
        else { return }
        layout.invalidateLayout(for: range)
    }

    /// Scrolls so the baseline of the line holding `anchor` sits `offset` below the top of the visible rect.
    func hold(_ anchor: Int, at offset: CGFloat) {
        guard let layout = textLayoutManager else { return }
        aimed = (anchor, offset)
        let visible = visibleRect
        // TextKit 2 sizes the view and stacks the viewport from estimates it refreshes as it lays the viewport out, and
        // places a line below text it has not laid out by that text's estimated height: lay out, scroll to the line, and
        // repeat until a layout leaves the line where it should be. A refresh can leave the clip view a fraction of a
        // pixel off the grid, where a scroll to a point lands up to a pixel from it, so the scroll moves by whole pixels
        // and lands within half of one; at either end of the text the view cannot scroll on.
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        for _ in 0..<4 {
            layout.textViewportLayoutController.layoutViewport()
            guard let now = baseline(at: anchor) else { return }
            let top = visibleRect.minY
            let step = ((now - offset - top) / pixel).rounded() * pixel
            guard step != 0 else { return }
            scroll(NSPoint(x: visible.minX, y: top + step))
            guard visibleRect.minY != top else { return }
        }
    }

    /// The one-range form calls this one, and Find's replace calls only this one.
    override func shouldChangeText(inRanges affectedRanges: [NSValue], replacementStrings: [String]?) -> Bool {
        let changes = super.shouldChangeText(inRanges: affectedRanges, replacementStrings: replacementStrings)
        if changes, let replacementStrings {
            history.willEdit(affectedRanges.map(\.rangeValue), with: replacementStrings)
        }
        if changes, affectedRanges.count == 1, let string = replacementStrings?.first {
            styler.landing = affectedRanges[0].rangeValue.location + string.utf16.count
        } else {
            styler.landing = nil
        }
        return changes
    }

    override func didChangeText() {
        history.didChangeText()
        snapshot?.removeFromSuperview()
        codeBar.show(block: nil)
        super.didChangeText()
        updateFocus()
    }

    /// A caret in a wrapped table row's cell, which its arrival lays out as text in its column, takes the downstream
    /// affinity, so at a wrap in the cell it draws at the start of the next line rather than at the end of the one above.
    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        let cell = ranges.count == 1 && ranges[0].rangeValue.length == 0 && isInWrappedCell(ranges[0].rangeValue.location)
        super.setSelectedRanges(ranges, affinity: cell ? .downstream : affinity, stillSelecting: stillSelecting)
        guard !stillSelecting else { return }
        typeInTheCaretsLine()
        marks.caretMoved()
        updateFocus()
        centerCaretSoon()
    }

    /// Whether `location` is in the text of a wrapped table row's cell: the caret's, or one the caret lays out when it
    /// arrives.
    private func isInWrappedCell(_ location: Int) -> Bool {
        let storage = textStorage!
        guard location < storage.length, let line = storage.attribute(.dewlineBlock, at: location, effectiveRange: nil) as? BlockLine,
            case .table(let rule) = line.role
        else { return false }
        let at = location - storage.mutableString.paragraphRange(for: NSRange(location: location, length: 0)).location
        return (rule.cells.map(\.source) + [rule.live].compactMap { $0 }).contains { NSLocationInRange(at, $0) }
    }

    /// Return breaks the line with CRLF in a note whose lines end that way. An empty line after the break is fresh.
    override func insertNewline(_ sender: Any?) {
        guard hasMarkedText() || !(editTable(.nextRow) || continueList()) else { return }
        let selection = selectedRange()
        let text = textStorage!.mutableString
        if !hasMarkedText(), NSMaxRange(selection) == text.length || [0x0A, 0x0D].contains(text.character(at: NSMaxRange(selection))) {
            styler.fresh = selection.location
        }
        if !hasMarkedText(), lineBreak == "\r\n" {
            insertText("\r\n", replacementRange: selectedRange())
        } else {
            super.insertNewline(sender)
        }
    }

    /// `text` with each LF as CRLF in a note whose lines end that way.
    func withLineBreaks(_ text: String) -> String {
        guard lineBreak == "\r\n" else { return text }
        var scalars = String.UnicodeScalarView()
        var last: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if scalar == "\n", last != "\r" { scalars.append("\r") }
            scalars.append(scalar)
            last = scalar
        }
        return String(scalars)
    }

    /// The break that ends the caret's line, or the line above on the last line; empty when neither has one.
    private var lineBreak: String {
        let text = textStorage!.mutableString
        var (start, end, contentsEnd) = (0, 0, 0)
        text.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: selectedRange().location, length: 0))
        if end == contentsEnd, start > 0 {
            text.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start - 1, length: 0))
        }
        return text.substring(with: NSRange(location: contentsEnd, length: end - contentsEnd))
    }

    override func insertTab(_ sender: Any?) {
        if let codeIndent, !hasMarkedText() { return insertText(codeIndent, replacementRange: selectedRange()) }
        guard hasMarkedText() || !(editTable(.nextCell) || indentItems(outdent: false)) else { return }
        let width = ThemeStore.shared.tabWidth
        if width > 0, !hasMarkedText() {
            insertText(String(repeating: " ", count: width), replacementRange: selectedRange())
        } else {
            super.insertTab(sender)
        }
    }

    override func insertBacktab(_ sender: Any?) {
        guard hasMarkedText() || !(editTable(.previousCell) || indentItems(outdent: true)) else { return }
        super.insertBacktab(sender)
    }

    /// Option-Return in a table does what Return does there.
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        guard hasMarkedText() || !editTable(.nextRow) else { return }
        super.insertNewlineIgnoringFieldEditor(sender)
    }

    /// Backspace at an item's text outdents a nested item and turns a top-level item's marker and task box into
    /// blanks, which make the line a continuation of the item above. At a continuation line's text, past its hidden
    /// blanks, it joins the line to the one above.
    override func deleteBackward(_ sender: Any?) {
        let caret = selectedRange()
        guard !hasMarkedText(), caret.length == 0 else { return super.deleteBackward(sender) }
        if let item = listItem(at: caret.location), item.content == caret.location {
            if item.parentIndent != nil {
                _ = indentItems(outdent: true)
            } else {
                let marker = NSRange(location: item.indent.location, length: item.content - item.indent.location)
                replace(marker, with: String(repeating: " ", count: marker.length), selecting: caret)
            }
            return
        }
        let storage = textStorage!
        let text = storage.mutableString
        var start = caret.location
        while start > 0, [0x20, 0x09].contains(text.character(at: start - 1)), storage.attribute(.dewlineSkip, at: start - 1, effectiveRange: nil) != nil {
            start -= 1
        }
        let line = text.lineRange(for: NSRange(location: start, length: 0))
        // A marker line's hidden blanks are an item's indent, not a continuation line's.
        let startsItem = styler.map.blocks(touching: NSRange(location: caret.location, length: 0)).contains { block in
            block.spans.contains { $0.kind == .item && (line.location...caret.location).contains(block.range.location + $0.range.location) }
        }
        guard start < caret.location, line.location > 0, !startsItem,
            text.substring(with: NSRange(location: line.location, length: start - line.location)).allSatisfy({ " \t>".contains($0) })
        else { return super.deleteBackward(sender) }
        var above = 0
        text.getLineStart(nil, end: nil, contentsEnd: &above, for: NSRange(location: line.location - 1, length: 0))
        replace(NSRange(location: above, length: caret.location - above), with: "")
    }

    /// Dims, by color alone, the text outside the caret's block, without touching the storage: the rendering attributes'
    /// validator dims what lies outside `focusRange`, and a move validates again the text in one range but not the other.
    private func updateFocus() {
        let length = textStorage?.length ?? 0
        var focus: NSRange?
        if focusMode, length > 0 {
            let caret = selectedRange().location
            focus = styler.map.blocks(in: NSRange(location: caret, length: 0)).first?.range
                ?? textStorage!.mutableString.paragraphRange(for: NSRange(location: min(caret, length), length: 0))
        }
        guard focus != focusRange else { return }
        // No range stands for the whole note.
        let whole = NSRange(location: 0, length: length)
        let ends = [focusRange ?? whole, focus ?? whole].flatMap { [min($0.location, length), min(NSMaxRange($0), length)] }.sorted()
        focusRange = focus
        styler.highlights.invalidate([NSRange(location: ends[0], length: ends[1] - ends[0]), NSRange(location: ends[2], length: ends[3] - ends[2])].filter { $0.length > 0 })
    }

    /// Centers the caret's line after the event in hand has laid the text out. The view snaps there: edits and caret
    /// moves never animate, so Reduce Motion needs no other path.
    private func centerCaretSoon() {
        guard typewriterMode, !centering else { return }
        centering = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.centering = false
                let length = self.textStorage!.length
                guard self.typewriterMode, length > 0 else { return }
                self.hold(min(self.selectedRange().location, length - 1), at: self.visibleRect.height / 2 + MarkdownStyler.bodyFont.capHeight / 2)
            }
        }
    }

    @objc func toggleFocusMode(_ sender: Any?) {
        focusMode.toggle()
    }

    @objc func toggleTypewriterMode(_ sender: Any?) {
        typewriterMode.toggle()
    }

    @objc func toggleSmartPunctuation(_ sender: Any?) {
        ThemeStore.shared.smartPunctuation.toggle()
    }

    /// Cmd-click follows a link, wikilink, embed, footnote or tag; a plain click follows a dewline: link. A click in the margin beside a foldable block folds or
    /// unfolds it, but one on a heading's shown markers places the caret; a click on a task box toggles it and leaves the caret where it was; a click on a
    /// wrapped table's drawn cell puts the caret at the end of its text.
    override func mouseDown(with event: NSEvent) {
        history.breakCoalescing()
        let point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.command) || link(at: point)?.url?.scheme?.lowercased() == "dewline", follow(at: point) { return }
        if let box = taskBox(at: point) { return toggleTask(at: box) }
        if let end = drawnCellEnd(at: point) { return setSelectedRange(NSRange(location: end, length: 0)) }
        guard point.x < textContainerOrigin.x, let (block, _) = foldable(at: point),
            point.x < textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0) - (shownHang(of: block) ?? 0)
        else { return super.mouseDown(with: event) }
        let anchor = NSMaxRange(textStorage!.mutableString.lineRange(for: NSRange(location: block.range.location, length: 0)))
        if styler.folds.contains(where: { $0.location == anchor }) {
            styler.setFolds(styler.folds.filter { $0.location != anchor })
        } else {
            fold(block)
        }
        needsDisplay = true
    }

    /// The end of the text of the table cell drawn at `point`, in this view's coordinates.
    private func drawnCellEnd(at point: NSPoint) -> Int? {
        guard !styler.showsSource, let layout = textLayoutManager, let content = layout.textContentManager else { return nil }
        let inContainer = CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        guard let fragment = layout.textLayoutFragment(for: inContainer) as? BlockFragment, case .table(let rule) = fragment.line.role,
            let cell = rule.cells.first(where: { fragment.frame(of: $0).offsetBy(dx: fragment.layoutFragmentFrame.minX, dy: fragment.layoutFragmentFrame.minY).contains(inContainer) })
        else { return nil }
        return content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location) + NSMaxRange(cell.source)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self && area.userInfo?["fold"] != nil { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: ["fold": true]))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        hoverFootnote(at: point)
        hoverCode(at: point)
        if link(at: point)?.url?.scheme?.lowercased() == "dewline" { NSCursor.pointingHand.set() }
        let hovered = point.x < textContainerOrigin.x + (textContainer?.size.width ?? 0) ? foldable(at: point)?.block.range.location : nil
        guard hovered != hoveredFold else { return }
        hoveredFold = hovered
        setNeedsDisplay(NSRect(x: 0, y: visibleRect.minY, width: textContainerOrigin.x, height: visibleRect.height))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoverCode(at: nil)
        guard hoveredFold != nil else { return }
        hoveredFold = nil
        setNeedsDisplay(NSRect(x: 0, y: visibleRect.minY, width: textContainerOrigin.x, height: visibleRect.height))
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + (Self.kept.map { NSPasteboard.PasteboardType($0.identifier) } + [.tiff, .fileURL]).filter { !super.readablePasteboardTypes.contains($0) }
    }

    /// Text pasted or dropped into a note whose lines end in CRLF takes CRLF.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if insertImages(from: pboard) { return true }
        guard type == .string, lineBreak == "\r\n", let text = pboard.string(forType: .string) else {
            return super.readSelection(from: pboard, type: type)
        }
        replace(selectedRange(), with: withLineBreaks(text))
        return true
    }

    /// Replaces `range` with `text` as one undoable edit of its own, named `name` in the Edit menu.
    func replaceAsOneEdit(_ range: NSRange, with text: String, named name: String = "") {
        history.perform(name) {
            guard shouldChangeText(in: range, replacementString: text) else { return }
            textStorage!.replaceCharacters(in: range, with: text)
            didChangeText()
        }
    }

    /// The baseline of the line holding the character at `index`, in this view's coordinates.
    func baseline(at index: Int) -> CGFloat? {
        guard index >= 0, index < textStorage!.length, let layout = textLayoutManager, let content = layout.textContentManager,
            let location = content.location(content.documentRange.location, offsetBy: index)
        else { return nil }
        layout.ensureLayout(for: NSTextRange(location: location))
        guard let fragment = layout.textLayoutFragment(for: location) else { return nil }
        let offset = content.offset(from: fragment.rangeInElement.location, to: location)
        guard let line = fragment.textLineFragments.first(where: { NSLocationInRange(offset, $0.characterRange) }) else { return nil }
        return textContainerOrigin.y + fragment.layoutFragmentFrame.minY + line.typographicBounds.minY + line.glyphOrigin.y
    }

    /// Runs the `MarkdownFormat` command in the sender's tag as one undoable edit named for it.
    @objc func format(_ sender: Any?) {
        guard !hasMarkedText(), let command = (sender as? NSMenuItem).flatMap({ MarkdownFormat(rawValue: $0.tag) }),
            let edit = command.edit(in: textStorage!.mutableString, selection: selectedRange())
        else { return }
        history.perform(command.name) {
            guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
            textStorage!.replaceCharacters(in: edit.range, with: edit.replacement)
            setSelectedRange(edit.selection)
            didChangeText()
        }
    }

    /// Runs `command` in the table holding the caret, moving to a cell or editing as one undoable edit named for it.
    /// False outside a table.
    func editTable(_ command: TableEditing) -> Bool {
        let selection = selectedRange()
        guard let table = styler.tables.range(at: selection.location),
            let edit = command.edit(in: textStorage!.mutableString, table: table, selection: selection)
        else { return false }
        if edit.range.length == 0, edit.replacement.isEmpty {
            setSelectedRange(edit.selection)
            scrollRangeToVisible(edit.selection)
            return true
        }
        history.perform(command.name) {
            guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
            // Return out of a table replaces the empty last row with a line break, which moves the fresh line onto the
            // line after it.
            if command == .nextRow, edit.range.length > 0 { styler.fresh = edit.range.location }
            textStorage!.replaceCharacters(in: edit.range, with: edit.replacement)
            setSelectedRange(edit.selection)
            didChangeText()
        }
        return true
    }

    /// A right-click in a table puts the caret there, unless the selection holds the click, and opens the menu with the
    /// table commands in a Table submenu at its top.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        let at = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        guard let menu, isEditable, styler.tables.range(at: at) != nil else { return menu }
        let selection = selectedRange()
        if !(selection.location...NSMaxRange(selection)).contains(at) { setSelectedRange(NSRange(location: at, length: 0)) }
        let table = NSMenu(title: "Table")
        for command in TableEditing.menu {
            table.addItem(withTitle: command.name, action: #selector(editTableItem(_:)), keyEquivalent: "").tag = command.rawValue
        }
        let item = NSMenuItem(title: table.title, action: nil, keyEquivalent: "")
        item.submenu = table
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    /// Format > Insert Row Above, Row Below, Column Left and Column Right, Delete Row and Delete Column, by the
    /// `TableEditing` in the sender's tag.
    @objc func editTableItem(_ sender: Any?) {
        guard !hasMarkedText(), let command = (sender as? NSMenuItem).flatMap({ TableEditing(rawValue: $0.tag) }), editTable(command) else {
            return NSSound.beep()
        }
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(format(_:)) { return isEditable }
        if menuItem.action == #selector(editTableItem(_:)) { return isEditable && styler.tables.range(at: selectedRange().location) != nil }
        if menuItem.action == #selector(keepChange(_:)) || menuItem.action == #selector(revertChange(_:)) {
            return changeToDecide != nil
        }
        switch menuItem.action {
        case #selector(keepAllChanges(_:)), #selector(revertAllChanges(_:)):
            return marks.live?.changes.values.contains(where: \.marked) == true
        case #selector(nextChange(_:)), #selector(previousChange(_:)):
            return Review.hasMarked(in: window)
        case #selector(toggleSource(_:)): menuItem.state = styler.showsSource ? .on : .off
        case #selector(toggleFocusMode(_:)): menuItem.state = focusMode ? .on : .off
        case #selector(toggleTypewriterMode(_:)): menuItem.state = typewriterMode ? .on : .off
        case #selector(toggleSmartPunctuation(_:)): menuItem.state = ThemeStore.shared.smartPunctuation ? .on : .off
        case #selector(unfoldBlock(_:)), #selector(unfoldAll(_:)): return !styler.folds.isEmpty
        default: return super.validateMenuItem(menuItem)
        }
        return true
    }
}

extension EditorTextView: VimHost {
    var vimText: NSString { textStorage!.mutableString }

    var vimSelection: NSRange {
        get { selectedRange() }
        set {
            setSelectedRange(newValue)
            scrollRangeToVisible(newValue)
        }
    }

    var vimClipboard: String? {
        get { NSPasteboard.general.string(forType: .string) }
        set {
            NSPasteboard.general.clearContents()
            if let newValue { NSPasteboard.general.setString(newValue, forType: .string) }
        }
    }

    /// Through shouldChangeText and didChangeText, as typing goes, so the styler, the change engine and undo see it.
    func vimReplace(_ range: NSRange, with string: String) {
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: string) else { return }
        textStorage!.replaceCharacters(in: range, with: NSAttributedString(string: string, attributes: styler.baseAttributes))
        didChangeText()
    }

    func vimUndo() {
        history.undoManager.undo()
    }

    func vimRedo() {
        history.undoManager.redo()
    }

    func vimSave() {
        NSApp.sendAction(#selector(NSDocument.save(_:)), to: nil, from: self)
    }

    func vimClose() {
        window?.performClose(nil)
    }

    func vimOpenRow(above: Bool) -> Int? {
        guard styler.tables.range(at: selectedRange().location) != nil else { return nil }
        _ = editTable(above ? .rowAbove : .rowBelow)
        return selectedRange().location
    }
}

/// The frame before a toggle, fading out over the new one; clicks go through to the text.
private final class Snapshot: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// The text container, as wide as the view less its margins on the left and 32 pt on the right. A fenced code
/// block's lines and a laid-out table's rows take its width; every other paragraph wraps at the measure, so it keeps
/// to `prose`, the column the margins center.
final class MeasureContainer: NSTextContainer {
    var prose = CGFloat.greatestFiniteMagnitude

    /// Sets each paragraph of `styled` but a fenced code block's, a laid-out table row's and a callout's, which wraps
    /// inside its well, to wrap `measure` points from the column's start, which a hanging paragraph lays out its hang
    /// left of; a narrower container wraps it at its own width.
    static func keepProse(_ styled: NSMutableAttributedString, to measure: CGFloat) {
        let text = styled.mutableString
        var narrowed: [NSParagraphStyle: [CGFloat: NSParagraphStyle]] = [:]
        var at = 0
        while at < styled.length {
            let paragraph = text.paragraphRange(for: NSRange(location: at, length: 0))
            at = NSMaxRange(paragraph)
            if styled.attribute(.dewlineCode, at: paragraph.location, effectiveRange: nil) != nil { continue }
            if styled.attribute(.dewlineCallout, at: paragraph.location, effectiveRange: nil) != nil { continue }
            if case .table = (styled.attribute(.dewlineBlock, at: paragraph.location, effectiveRange: nil) as? BlockLine)?.role { continue }
            let hang = styled.attribute(.dewlineHang, at: paragraph.location, effectiveRange: nil) as? CGFloat ?? 0
            styled.enumerateAttribute(.paragraphStyle, in: paragraph) { value, run, _ in
                let style = value as? NSParagraphStyle ?? .default
                let narrow = narrowed[style]?[hang] ?? {
                    let copy = style.mutableCopy() as! NSMutableParagraphStyle
                    copy.tailIndent = measure + hang
                    narrowed[style, default: [:]][hang] = copy
                    return copy
                }()
                styled.addAttribute(.paragraphStyle, value: narrow, range: run)
            }
        }
    }
}

extension NSTextContainer {
    /// The width prose lays out in: the measure's column, which code blocks and tables may run past.
    var column: CGFloat {
        min((self as? MeasureContainer)?.prose ?? size.width, size.width)
    }
}

extension NSAttributedString.Key {
    /// Marks a block quote's paragraph, which draws a rule at the column's left edge.
    static let dewlineQuote = NSAttributedString.Key("DewlineQuote")
}

/// The layout manager's delegate: `BlockFragments` lays out drawn blocks, a code block's lines start at its well, a
/// paragraph's hanging markers sit in the margin, a list item with a hidden bullet draws its dot with its own line, so the
/// dot moves whenever the line does, and no line breaks between a hidden marker and the text it closes, such as a code
/// span's closing backtick and the period after it, nor between a number and its unit, nor before a code line's last
/// one or two punctuation characters, such as its opening brace.
private final class Fragments: NSObject, NSTextLayoutManagerDelegate {
    private let blocks = BlockFragments()

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        guard let paragraph = textElement as? NSTextParagraph, paragraph.attributedString.length > 0,
            paragraph.attributedString.attribute(.dewlineBlock, at: 0, effectiveRange: nil) == nil
        else { return blocks.textLayoutManager(textLayoutManager, textLayoutFragmentFor: location, in: textElement) }
        if let code = paragraph.attributedString.attribute(.dewlineCode, at: 0, effectiveRange: nil) as? CodeWell {
            return CodeFragment(code, textElement: textElement)
        }
        if let hang = paragraph.attributedString.attribute(.dewlineHang, at: 0, effectiveRange: nil) as? CGFloat {
            return HangFragment(hang: hang, textElement: textElement)
        }
        guard let bullet = BulletFragment.bullet(in: paragraph.attributedString) else {
            return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
        }
        return BulletFragment(bullet: bullet, textElement: textElement)
    }

    func textLayoutManager(_ textLayoutManager: NSTextLayoutManager, shouldBreakLineBefore location: any NSTextLocation, hyphenating: Bool) -> Bool {
        guard let content = textLayoutManager.textContentManager as? NSTextContentStorage, let storage = content.textStorage else { return true }
        let at = content.offset(from: content.documentRange.location, to: location)
        guard at > 0, at < storage.length else { return true }
        let text = storage.mutableString
        // A table row laid out for the caret's cell starts no line before the cell's text.
        if let line = storage.attribute(.dewlineBlock, at: at, effectiveRange: nil) as? BlockLine, case .table(let rule) = line.role, let live = rule.live,
            at <= text.paragraphRange(for: NSRange(location: at, length: 0)).location + live.location {
            return false
        }
        if storage.attribute(.dewlineCode, at: at, effectiveRange: nil) != nil, Self.isClosing(text, from: at) { return false }
        // A unit of 1 to 3 letters stays on the line of the number before it.
        if at >= 2, text.character(at: at - 1) == 0x20, (0x30...0x39).contains(text.character(at: at - 2)) {
            var end = at
            while end < min(text.length, at + 4), let letter = UnicodeScalar(text.character(at: end)), CharacterSet.letters.contains(letter) { end += 1 }
            if (1...3).contains(end - at) { return false }
        }
        guard (storage.attribute(.font, at: at, effectiveRange: nil) as? NSFont)?.pointSize ?? 1 < 1 else { return true }
        return [0x20, 0x09, 0x0A, 0x0D, 0xA0].contains(storage.mutableString.character(at: at - 1))
    }

    private static let punctuation = CharacterSet.punctuationCharacters.union(.symbols)

    /// Whether the line from `at` to its end is 1 or 2 punctuation characters, blanks aside: `{`, `{}`, `);` or `=>`.
    private static func isClosing(_ text: NSString, from at: Int) -> Bool {
        var count = 0
        for index in at..<text.length {
            let character = text.character(at: index)
            if character == 0x0A || character == 0x0D { break }
            if character == 0x20 || character == 0x09 { continue }
            count += 1
            guard count <= 2, let scalar = UnicodeScalar(character), punctuation.contains(scalar) else { return false }
        }
        return count > 0
    }
}

/// A fenced code block's line, which wraps at its well's right edge.
private final class CodeFragment: NSTextLayoutFragment {
    private let code: CodeWell

    init(_ code: CodeWell, textElement: NSTextElement) {
        self.code = code
        super.init(textElement: textElement, range: textElement.elementRange)
    }

    required init?(coder: NSCoder) {
        fatalError("CodeFragment is built in code")
    }

    private var container: MeasureContainer? {
        textLayoutManager?.textContainer as? MeasureContainer
    }

    /// Its lines wrap at the well's right edge, short of the container's.
    override var trailingPadding: CGFloat {
        guard let container else { return 0 }
        return container.size.width - 2 * container.lineFragmentPadding - container.well(code)
    }
}

/// A paragraph whose first characters hang `.dewlineHang` points into the left margin, carets and clicks with them.
private final class HangFragment: NSTextLayoutFragment {
    private let hang: CGFloat

    init(hang: CGFloat, textElement: NSTextElement) {
        self.hang = hang
        super.init(textElement: textElement, range: textElement.elementRange)
    }

    required init?(coder: NSCoder) {
        fatalError("HangFragment is built in code")
    }

    override var leadingPadding: CGFloat {
        -hang
    }
}
