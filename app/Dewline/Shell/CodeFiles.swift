import AppKit

/// Source and config files, which open as highlighted code.
enum CodeFile {
    /// The highlighting pack's 51 languages by extension, Markdown aside, with JSON, YAML, TOML and INI. Launch
    /// Services gets the same list from project.yml.
    static let extensions: Set<String> = [
        "py", "pyi", "pyw", "js", "jsx", "mjs", "cjs", "ts", "tsx", "cts", "java", "c", "h", "cpp", "cc", "cxx", "c++",
        "hpp", "hh", "hxx", "cs", "go", "rs", "php", "rb", "swift", "kt", "kts", "scala", "sc", "r", "dart", "lua", "pl",
        "pm", "hs", "ex", "exs", "erl", "hrl", "clj", "cljs", "cljc", "fs", "fsx", "fsi", "ml", "mli", "jl", "m", "mm",
        "groovy", "gradle", "ps1", "psm1", "sh", "bash", "zsh", "fish", "sql", "html", "htm", "css", "scss", "sass",
        "json", "jsonc", "json5", "yaml", "yml", "toml", "xml", "mk", "cmake", "graphql", "gql", "proto", "tf", "hcl",
        "nix", "zig", "diff", "patch", "tex", "typ", "asm", "s", "ini", "dockerfile",
    ]

    /// Files known by their whole name, lowercased, and the language each is highlighted as.
    private static let names = [
        "dockerfile": "dockerfile", "containerfile": "dockerfile", "makefile": "makefile", "gnumakefile": "makefile",
        "cmakelists.txt": "cmake",
    ]

    /// The language `url` is highlighted as: its extension, or "dockerfile" for a Dockerfile; nil when it isn't code.
    static func language(of url: URL) -> String? {
        let name = url.lastPathComponent.lowercased()
        if let language = names[name] { return language }
        let ext = url.pathExtension.lowercased()
        return extensions.contains(ext) ? ext : nil
    }

    /// Sources Dewline typesets.
    static let typeset: Set<String> = ["typ", "tex"]

    /// What Tab inserts in `text`: a tab when more lines start with a tab than with spaces, else the step its
    /// space-indented lines most often deepen by. Nil when no line is indented.
    static func indentation(of text: String) -> String? {
        var tabs = 0
        var steps: [Int: Int] = [:]
        var last = 0
        for line in text.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
            if line.first == "\t" {
                tabs += 1
                continue
            }
            let spaces = line.prefix { $0 == " " }.count
            if spaces > last { steps[spaces - last, default: 0] += 1 }
            last = spaces
        }
        let spaced = steps.values.reduce(0, +)
        guard tabs > 0 || spaced > 0 else { return nil }
        if tabs > spaced { return "\t" }
        let step = steps.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }!.key
        return String(repeating: " ", count: min(step, 8))
    }

    /// The name of a code file in the sidebar and Quick Open: a little dimmer than a note's, between `ink` and `ink2`,
    /// so it keeps `ink2`'s contrast.
    @MainActor static var ink: NSColor {
        Chrome.color(.ink).blended(withFraction: 0.5, of: Chrome.color(.ink2)) ?? Chrome.color(.ink2)
    }
}

/// Line numbers for a code file and for Source mode, in SF Mono `ink3` left of the text, one per paragraph at its
/// first line: at the ruler's edge beside a code file, and 12 pt left of a note's text, which keeps its x in the margin
/// past the ruler. In a code file a marked change reads as a diff: "−" and the old numbers beside the old lines its ghost
/// sets above the new ones, and "+" beside each line it wrote.
final class LineNumbers: NSRulerView {
    private weak var textView: EditorTextView?
    /// The UTF-16 offset each line starts at, moved with each edit.
    private var starts: [Int]?
    /// The lines the last typesetting found errors on, whose numbers draw in `codeDeleted`, with the first error's
    /// message on each; a change's stamp says the error on its lines.
    var errors: [Int: String] = [:] {
        didSet {
            redraw()
            textView?.marks.refresh()
        }
    }

    init(textView: EditorTextView, in scrollView: NSScrollView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        // Every edit, the text set on opening and an outside write's landing too.
        NotificationCenter.default.addObserver(self, selector: #selector(textChanged(_:)), name: NSTextStorage.didProcessEditingNotification, object: textView.textStorage)
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        fit()
    }

    required init(coder: NSCoder) {
        fatalError("LineNumbers is built in code")
    }

    override var isFlipped: Bool { true }

    private var font: NSFont {
        Chrome.mono(11)
    }

    @objc private func textChanged(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        update(storage.mutableString, edited: storage.editedRange, delta: storage.changeInLength)
        fit()
        redraw()
    }

    /// The ruler and the numbers drawn past its edge.
    @objc private func redraw() {
        setNeedsDisplay(NSRect(x: 0, y: bounds.minY, width: max(bounds.width, numbersEnd), height: bounds.height))
    }

    /// Where each number ends, in this ruler's coordinates.
    var numbersEnd: CGFloat {
        guard let textView, textView.styler.code == nil else { return ruleThickness - 8 }
        return convert(NSPoint(x: textView.textContainerOrigin.x + (textView.textContainer?.lineFragmentPadding ?? 0) - 12, y: 0), from: textView).x
    }

    /// The room a code file's "−" and "+" take left of the numbers.
    private var signRoom: CGFloat {
        textView?.styler.code == nil ? 0 : ceil(NSAttributedString(string: "\u{2212}", attributes: [.font: font]).size().width) + 4
    }

    /// Wide enough for the last line's number and 8 pt either side, and a code file's signs.
    private func fit() {
        let digits = String(max(lineStarts().count, 100)).count
        let width = ceil(CGFloat(digits) * NSAttributedString(string: "0", attributes: [.font: font]).size().width) + 16 + signRoom
        if ruleThickness != width { ruleThickness = width }
    }

    /// The first typesetting error on the lines `range` covers.
    func error(in range: NSRange) -> String? {
        guard !errors.isEmpty else { return nil }
        let starts = lineStarts()
        let first = Self.count(starts, through: range.location)
        let last = Self.count(starts, through: max(NSMaxRange(range) - 1, range.location))
        return (first...max(last, first)).lazy.compactMap { self.errors[$0] }.first
    }

    /// Where each line starts, as TextKit splits paragraphs: after a line feed, a lone carriage return, CRLF or U+2029.
    func lineStarts() -> [Int] {
        if let starts { return starts }
        let text = textView?.textStorage?.mutableString ?? ""
        let found = [0] + Self.starts(in: text, NSRange(location: 0, length: text.length))
        starts = found
        return found
    }

    /// Moves the starts past an edit and finds the ones in it again, from the character before it: a carriage return
    /// there starts a line or not by what follows it. An edit costs its own length, not the note's.
    private func update(_ text: NSString, edited: NSRange, delta: Int) {
        guard var found = starts else { return }
        let from = max(edited.location - 1, 0)
        let low = Self.count(found, through: from)
        let high = Self.count(found, through: NSMaxRange(edited) - delta + 1)
        for index in high..<found.count { found[index] += delta }
        found.replaceSubrange(low..<high, with: Self.starts(in: text, NSRange(location: from, length: min(NSMaxRange(edited) + 1, text.length) - from)))
        starts = found
    }

    /// The lines that start after the characters in `range` of `text`.
    private static func starts(in text: NSString, _ range: NSRange) -> [Int] {
        var found: [Int] = []
        // One more character than a pass reads, to see whether a carriage return ends CRLF.
        var buffer = [unichar](repeating: 0, count: min(range.length, 1 << 16) + 1)
        var at = range.location
        while at < NSMaxRange(range) {
            let count = min(buffer.count - 1, NSMaxRange(range) - at)
            let read = min(count + 1, text.length - at)
            text.getCharacters(&buffer, range: NSRange(location: at, length: read))
            for index in 0..<count {
                let character = buffer[index]
                let next = index + 1 < read ? buffer[index + 1] : 0
                if character == 0x0A || character == 0x2029 || (character == 0x0D && next != 0x0A) { found.append(at + index + 1) }
            }
            at += count
        }
        return found
    }

    /// How many of `starts` are at or before `offset`: the line number there.
    private static func count(_ starts: [Int], through offset: Int) -> Int {
        var (low, high) = (0, starts.count)
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    override func draw(_ dirtyRect: NSRect) {
        ThemeStore.shared.color(.paper).setFill()
        // A view draws past its bounds unless it clips, and the text sits beside this one.
        dirtyRect.intersection(bounds).fill()
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layout = textView.textLayoutManager, let content = layout.textContentManager,
            let viewport = layout.textViewportLayoutController.viewportRange
        else { return }
        let starts = lineStarts()
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ThemeStore.shared.color(.ink3)]
        let failed: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ThemeStore.shared.color(.codeDeleted)]
        let signs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ThemeStore.shared.color(.ink2)]
        let origin = textView.textContainerOrigin
        let diff = textView.marks.diff
        let end = numbersEnd
        func draw(_ index: Int, sign: String?, baseline: CGFloat, style: [NSAttributedString.Key: Any]) {
            let y = convert(NSPoint(x: 0, y: baseline), from: textView).y - font.ascender
            let number = NSAttributedString(string: "\(index)", attributes: style)
            number.draw(at: NSPoint(x: end - number.size().width, y: y))
            if let sign { NSAttributedString(string: sign, attributes: signs).draw(at: NSPoint(x: 4, y: y)) }
        }
        layout.enumerateTextLayoutFragments(from: viewport.location) { fragment in
            guard fragment.rangeInElement.location.compare(viewport.endLocation) == .orderedAscending else { return false }
            let offset = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            let end = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.endLocation)
            guard let line = fragment.textLineFragments.first else { return true }
            let top = origin.y + fragment.layoutFragmentFrame.minY
            let index = Self.count(starts, through: offset)
            // The old lines take the space before the line, a line's pitch each.
            if let old = diff.removed.first(where: { $0.at == offset }), old.lines > 0 {
                let pitch = line.typographicBounds.minY / CGFloat(old.lines)
                for k in 0..<old.lines {
                    draw(index - old.added + k, sign: "\u{2212}", baseline: top + CGFloat(k) * pitch + line.glyphOrigin.y, style: attributes)
                }
            }
            let written = diff.written.contains { $0.location < max(end, offset + 1) && NSMaxRange($0) > offset }
            draw(index, sign: written ? "+" : nil, baseline: top + line.typographicBounds.minY + line.glyphOrigin.y, style: errors[index] != nil ? failed : attributes)
            return true
        }
    }
}
