import AppKit

/// Book / magazine reading view. Note 0227 put the page's translation on
/// the right half; note 0733 (the user's design decision, after the
/// misuzu_zip video; docs/ref-misuzu-book.jpg) makes it a dark,
/// translucent box over nearly the whole picture with the page in TWO
/// COLUMNS. Lines appear as their translations finish, with
/// 「読み物モード：翻訳中...」 and 「...（続きを翻訳中）」 in the header
/// until the page is done; a new page replaces the old one at once.
/// Nothing is cut: the type shrinks to a floor to fit, and beyond that
/// the right column runs on and the box scrolls.
final class BookReaderWindow: NSPanel {
    private let scroll = NSScrollView()
    private let pageView = BookPageView()
    private var entries: [(translation: String, source: String)] = []
    private var expected = 0
    /// Pages (note 1035 B5): a page that does not fit at the floor size is
    /// split, and the pages turn every few seconds (display setting).
    private var pageIndex = 0
    private var pageTimer: Timer?

    // Mirror for the recorder (burned into recorded frames while the
    // view is up), read off the capture frame queue.
    private static let mirrorLock = NSLock()
    private static var mirrored: [(translation: String, source: String)] = []
    private static var mirroredPending = false
    private static var mirroredVisible = false

    /// The page for the recorder, or [] when the view is not up. While
    /// the page is still being translated the list ends with an entry
    /// whose translation and source are both empty (the renderer shows
    /// the "translating" header for it).
    static func blocksForRecording() -> [(translation: String, source: String)] {
        mirrorLock.lock(); defer { mirrorLock.unlock() }
        guard mirroredVisible else { return [] }
        var out = mirrored
        if let label = mirroredPage { out.append((translation: label, source: ReadingLayout.pageMarker)) }
        if mirroredPending { out.append((translation: "", source: "")) }
        return out
    }
    private static var mirroredPage: String?
    private static func setMirror(_ entries: [(translation: String, source: String)]? = nil,
                                  pending: Bool? = nil, visible: Bool? = nil) {
        mirrorLock.lock()
        if let entries { mirrored = entries }
        if let pending { mirroredPending = pending }
        if let visible { mirroredVisible = visible }
        mirrorLock.unlock()
    }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // Not click-through: a long page scrolls with the trackpad. The
        // game is on the console, so nothing underneath needs the mouse.
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = ReadingLayout.background.cgColor
        container.layer?.cornerRadius = 10
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.documentView = pageView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        contentView = container
    }

    /// The box the page is laid out against: nearly the whole preview
    /// picture (ref-misuzu-book.jpg). The window's actual on-screen
    /// frame may be smaller than this (see render()); layout itself
    /// always targets the full box, so a short page is never given
    /// extra width or a smaller column to wrap into just because the
    /// box ends up displayed shorter.
    private var fullBox: NSRect = .zero

    func align(to previewContent: NSRect) {
        let box = ReadingLayout.bookBox(in: previewContent)
        guard box != fullBox else { return }
        fullBox = box
        render()
    }

    /// Starts a new page: the old page's text goes at once.
    func beginPage(expectedBlocks: Int) {
        entries = []
        expected = expectedBlocks
        pageIndex = 0
        pageTimer?.invalidate()
        pageTimer = nil
        render()
        scroll.contentView.scroll(to: .zero)
        orderFrontRegardless()
        Self.setMirror([], pending: expectedBlocks > 0, visible: true)
    }

    /// Adds one translated block (in reading order).
    func append(translation: String, source: String) {
        let trimmed = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        // A second block with the same wording (upstream dedup should
        // already have caught the common cause, a duplicated OCR hit,
        // in AppDelegate.dedupedBlocks) is dropped here too rather than
        // shown a second time — the floor-size column that fits one
        // short paragraph has room for exactly one, so a duplicate
        // overflowed into the right column next to the first.
        if trimmed.isEmpty || trimmed == source.trimmingCharacters(in: .whitespacesAndNewlines)
            || entries.contains(where: { $0.translation == trimmed }) {
            expected = max(0, expected - 1)
        } else {
            entries.append((translation: trimmed, source: source))
        }
        render()
    }

    func finishPage() {
        expected = entries.count
        render()
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        pageTimer?.invalidate()
        pageTimer = nil
        Self.setMirror(visible: false)
    }

    private func render() {
        guard fullBox.width > 0, fullBox.height > 0 else { return }
        // Layout always targets the full box's size, never the
        // window's current (possibly already-shrunk) frame — using
        // frame.size here would feed a shrunk box back into the next
        // render as a smaller box, shrinking again, forever.
        let size = fullBox.size
        let pending = entries.count < expected
        let pages = ReadingLayout.bookPages(paragraphs: entries.map(\.translation), box: size)
        if pageIndex >= pages.count { pageIndex = 0 }
        let page = pages[pageIndex]
        let layout = ReadingLayout.bookLayout(paragraphs: page, pending: pending, box: size, growRight: true)
        let label = pages.count > 1 ? "\(pageIndex + 1)/\(pages.count)" : nil
        layout.pageLabel = label
        pageView.layout = layout
        pageView.frame = NSRect(x: 0, y: 0, width: size.width, height: layout.neededHeight)
        pageView.needsDisplay = true
        // Addendum 57 (item 4 of the 2026-12-26 (Sat) brief): a short
        // page does not need "nearly the whole picture" of dark
        // overlay. Confirmed visually (burn-in render that day): a
        // two-paragraph poster (addendum 52 made posters book pages
        // too) left 90%+ of the fixed-size box empty, and a two-
        // paragraph memorial panel left the bottom 60% empty —
        // exactly the kind of unnecessary screen coverage the same
        // night's button-overlap report also came from. The window
        // shrinks to the content's actual height, with a little
        // headroom, down to a floor that still reads as a proper
        // panel (not a sliver), and never grows past the full box a
        // genuine multi-paragraph book still needs — the floor and
        // headroom only shrink the box, they never let fewer columns
        // or a smaller font be used than bookLayout already chose.
        let minDisplayHeight = size.height * 0.22
        let displayHeight = min(size.height, max(minDisplayHeight, layout.contentHeight + size.height * 0.02))
        let displayFrame = NSRect(x: fullBox.minX, y: fullBox.maxY - displayHeight,
                                  width: fullBox.width, height: displayHeight)
        if displayFrame != frame {
            setFrame(displayFrame, display: true)
        }
        // The recorder burns the page on screen.
        let shown = Set(page)
        Self.mirrorLock.lock(); Self.mirroredPage = label; Self.mirrorLock.unlock()
        Self.setMirror(entries.filter { shown.contains($0.translation) }, pending: pending)
        if pages.count > 1, pageTimer == nil {
            let timer = Timer(timeInterval: DisplaySettings.readingPageSeconds, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.pageIndex += 1
                self.render()
            }
            RunLoop.main.add(timer, forMode: .common)
            pageTimer = timer
        } else if pages.count <= 1 {
            pageTimer?.invalidate()
            pageTimer = nil
        }
    }

    /// The page as drawn (test rendering).
    func renderContent() -> NSImage? {
        guard let view = contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        render()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}

private final class BookPageView: NSView {
    var layout: ReadingLayout.BookLayout?
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        layout?.draw(at: .zero, boxSize: bounds.size)
    }
}
