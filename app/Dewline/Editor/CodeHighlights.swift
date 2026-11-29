import AppKit
import MdCore
import Synchronization

/// Colors fenced code by its language (record 0008). `core::highlight` finds the spans off the main thread, and the
/// colors go on as TextKit 2 rendering attributes, which redraw without layout. A block whose language has no syntax
/// stays plain monospace.
@MainActor
final class CodeHighlights {
    weak var textView: EditorTextView?

    struct Entry {
        let id: UInt64
        /// The code between the fences.
        var range: NSRange
        var language: String
        /// The code the last request was for.
        var text: String
        /// In offsets from `range.location`, in order.
        var spans: [CodeSpan]
    }

    /// In text order.
    private(set) var entries: [Entry] = []
    /// The layout fragments checked since their text was last invalidated.
    private let colored = NSHashTable<NSTextLayoutFragment>.weakObjects()
    private static var lastID: UInt64 = 0
    /// One worker for the app.
    private nonisolated static let highlighter = Bundle.main.url(forResource: "Syntaxes", withExtension: "packdump").map(CodeHighlighter.init)
    /// The code each block's newest request is for, so requests an edit overtook skip the worker.
    private nonisolated static let wanted = Mutex<[UInt64: String]>([:])
    private let queue = DispatchQueue(label: "dev.arkwerx.dewline.highlight", qos: .userInitiated)

    /// Copies the bundle's syntaxes into the app group's folder, where the Quick Look preview's sandbox reads them, when
    /// the copy there differs.
    nonisolated static func publishForPreview() {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "DewlineAppGroup") as? String,
            let source = Bundle.main.url(forResource: "Syntaxes", withExtension: "packdump"),
            let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return }
        DispatchQueue.global(qos: .utility).async {
            let target = folder.appending(path: "Syntaxes.packdump")
            guard let data = try? Data(contentsOf: source), (try? Data(contentsOf: target)) != data else { return }
            try? data.write(to: target, options: .atomic)
        }
    }

    /// Moves the entries past an edit. An edit inside a block's code keeps the spans it missed until the new ones come.
    func textDidChange(edited: NSRange, delta: Int) {
        let oldEnd = NSMaxRange(edited) - delta
        var gone = IndexSet()
        for index in entries.indices {
            let range = entries[index].range
            if NSMaxRange(range) <= edited.location, range.length > 0 { continue }
            if edited.location < range.location, oldEnd <= range.location {
                entries[index].range.location += delta
                continue
            }
            guard range.location <= edited.location, oldEnd <= NSMaxRange(range) else {
                gone.insert(index)
                continue
            }
            let (start, end) = (edited.location - range.location, oldEnd - range.location)
            entries[index].range.length += delta
            entries[index].spans = entries[index].spans.compactMap { span in
                if NSMaxRange(span.range) <= start { return span }
                guard span.range.location >= end else { return nil }
                return CodeSpan(range: NSRange(location: span.range.location + delta, length: span.range.length), codeClass: span.codeClass)
            }
        }
        for index in gone.reversed() { forget(entries.remove(at: index)) }
    }

    /// Matches the entries in `paragraphs` to the fenced blocks there, and asks for the spans of code that changed.
    func update(_ blocks: [BlockMap.Block], in paragraphs: NSRange, text: NSString) {
        var seen = Set<UInt64>()
        for block in blocks {
            for span in block.spans where span.kind == .fencedCode && span.content.length > 0 {
                let range = NSRange(location: block.range.location + span.content.location, length: span.content.length)
                let fence = NSRange(location: block.range.location + span.range.location, length: span.content.location - span.range.location)
                let language = Self.language(text.substring(with: fence))
                guard !language.isEmpty else { continue }
                seen.insert(want(range, language: language, code: text.substring(with: range)))
            }
        }
        entries.removeAll { entry in
            let gone = NSIntersectionRange(entry.range, paragraphs).length > 0 && !seen.contains(entry.id)
            if gone { forget(entry) }
            return gone
        }
    }

    /// Highlights all of `text` as one block in `language`, as for a code file.
    func update(file language: String, text: NSString) {
        let id = want(NSRange(location: 0, length: text.length), language: language, code: text as String)
        entries.removeAll { entry in
            if entry.id != id { forget(entry) }
            return entry.id != id
        }
    }

    /// The entry for the code at `range`, which asks for new spans when its code or language changed.
    private func want(_ range: NSRange, language: String, code: String) -> UInt64 {
        let index = entries.firstIndex { NSIntersectionRange($0.range, range).length > 0 || $0.range.location == range.location }
        if let index, entries[index].text == code, entries[index].language == language {
            entries[index].range = range
            return entries[index].id
        }
        var entry: Entry
        if let index {
            entry = entries.remove(at: index)
            if entry.language != language { entry.spans = [] }
            (entry.range, entry.language, entry.text) = (range, language, code)
        } else {
            Self.lastID += 1
            entry = Entry(id: Self.lastID, range: range, language: language, text: code, spans: [])
        }
        entries.insert(entry, at: entries.firstIndex { $0.range.location > range.location } ?? entries.endIndex)
        request(entry)
        return entry.id
    }

    /// Recolors every block, as after a theme change.
    func recolor() {
        invalidate([NSRange(location: 0, length: textView?.textStorage?.length ?? 0)])
    }

    /// Drops the rendering attributes of `ranges` and validates their lines again, at once in the viewport: invalidating
    /// waits for each line's next draw, which lines already on screen may not get.
    func invalidate(_ ranges: [NSRange]) {
        guard let layout = textView?.textLayoutManager, let content = layout.textContentManager else { return }
        let invalidated = ranges.compactMap { textRange($0, in: content) }
        for range in invalidated {
            layout.removeRenderingAttribute(.foregroundColor, for: range)
            layout.invalidateRenderingAttributes(for: range)
        }
        for fragment in colored.allObjects where invalidated.contains(where: fragment.rangeInElement.intersects) {
            colored.remove(fragment)
        }
        validateViewport(invalidated)
    }

    /// Sets the colors of the code in `fragment`, then the Focus dim over its part outside the caret's block: the layout
    /// manager's rendering-attributes validator.
    func validate(_ layout: NSTextLayoutManager, _ fragment: NSTextLayoutFragment) {
        guard let content = layout.textContentManager else { return }
        let start = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        let range = NSRange(location: start, length: content.offset(from: fragment.rangeInElement.location, to: fragment.rangeInElement.endLocation))
        layout.removeRenderingAttribute(.foregroundColor, for: fragment.rangeInElement)
        for entry in entries where NSIntersectionRange(entry.range, range).length > 0 {
            let local = range.location - entry.range.location
            var low = 0, high = entry.spans.count
            while low < high {
                let middle = (low + high) / 2
                if NSMaxRange(entry.spans[middle].range) <= local { low = middle + 1 } else { high = middle }
            }
            for span in entry.spans[low...] {
                guard span.range.location < local + range.length else { break }
                let part = NSIntersectionRange(NSRange(location: entry.range.location + span.range.location, length: span.range.length), range)
                guard part.length > 0, let color = Self.color(span.codeClass), let textRange = textRange(part, in: content) else { continue }
                layout.addRenderingAttribute(.foregroundColor, value: color, for: textRange)
            }
        }
        guard let focus = textView?.focusRange else { return }
        for side in [NSRange(location: 0, length: focus.location), NSRange(location: NSMaxRange(focus), length: NSMaxRange(range))] {
            guard let outside = textRange(NSIntersectionRange(side, range), in: content), !outside.isEmpty else { continue }
            layout.addRenderingAttribute(.foregroundColor, value: ThemeStore.shared.color(.syntax), for: outside)
        }
    }

    private func request(_ entry: Entry) {
        guard let highlighter = Self.highlighter else {
            assertionFailure("The bundle has no Syntaxes.packdump")
            return
        }
        let (id, language, text) = (entry.id, entry.language, entry.text)
        Self.wanted.withLock { $0[id] = text }
        queue.async { [weak self] in
            guard Self.wanted.withLock({ $0[id] == text }), let spans = highlighter.highlight(block: id, language: language, text: text) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.install(spans, for: id, text: text) }
            }
        }
    }

    private func install(_ spans: [CodeSpan], for id: UInt64, text: String) {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.text == text }) else { return }
        entries[index].spans = spans
        invalidate([entries[index].range])
    }

    /// Checks the lines in the viewport not checked since their text was last invalidated, validates those with code
    /// colors or outside Focus, and marks for display those and the lines in `invalidated`, which nothing else asks for
    /// in a window in the background. Only those: enumerating the rest would make a layout fragment for every line in
    /// the document.
    func validateViewport(_ invalidated: [NSTextRange] = []) {
        guard let textView, !entries.isEmpty || textView.focusRange != nil || !invalidated.isEmpty,
            let layout = textView.textLayoutManager, let content = layout.textContentManager,
            let viewport = layout.textViewportLayoutController.viewportRange
        else { return }
        let origin = textView.textContainerOrigin
        layout.enumerateTextLayoutFragments(from: viewport.location) { fragment in
            let element = fragment.rangeInElement
            guard element.location.compare(viewport.endLocation) == .orderedAscending else { return false }
            if !colored.contains(fragment) {
                colored.add(fragment)
                let start = content.offset(from: content.documentRange.location, to: element.location)
                let range = NSRange(location: start, length: content.offset(from: element.location, to: element.endLocation))
                let changes = textView.focusRange.map { NSIntersectionRange($0, range) != range } ?? false
                    || entries.contains { !$0.spans.isEmpty && NSIntersectionRange($0.range, range).length > 0 }
                if changes { validate(layout, fragment) }
                if changes || invalidated.contains(where: element.intersects) {
                    textView.setNeedsDisplay(fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y))
                }
            }
            return element.endLocation.compare(viewport.endLocation) == .orderedAscending
        }
    }

    private func forget(_ entry: Entry) {
        Self.wanted.withLock { _ = $0.removeValue(forKey: entry.id) }
        Self.highlighter?.forget(entry.id)
    }

    private func textRange(_ range: NSRange, in content: NSTextContentManager) -> NSTextRange? {
        let document = content.documentRange.location
        guard let start = content.location(document, offsetBy: range.location),
            let end = content.location(document, offsetBy: NSMaxRange(range))
        else { return nil }
        return NSTextRange(location: start, end: end)
    }

    /// The info string's first word, as GitHub reads a fence's language: ` ```rust,ignore ` and ` ```{python} ` too.
    nonisolated static func language(_ fence: String) -> String {
        let info = fence.drop { $0 == " " || $0 == "`" || $0 == "~" }
        let word = info.prefix { !$0.isWhitespace && $0 != "," }
        return word.trimmingCharacters(in: CharacterSet(charactersIn: "{}.")).lowercased()
    }

    private static func color(_ codeClass: CodeClass) -> NSColor? {
        let token: Token? = switch codeClass {
        case .comment: .codeComment
        case .string: .codeString
        case .escape, .number, .constant: .codeNumber
        case .keyword: .codeKeyword
        case .type: .codeType
        case .function: .codeFunction
        case .tag, .attribute: .codeTag
        case .inserted: .codeInserted
        case .deleted: .codeDeleted
        case .heading: .heading
        case .operator: nil
        }
        return token.map(ThemeStore.shared.color)
    }
}
