import AppKit
import CodeInsightCore
import CodeInsightReaderCore
import Foundation
import PDFKit
import Testing
import WebKit
@testable import CodeInsightApp

@MainActor
@Test
func nonSourcePreviewMarkdownAndPlainTextStaySeparateFromSourceReader() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }

    let markdown = try nonSourcePreviewFile(
        root: root,
        name: "README.md",
        bytes: Array("# Title\n\ndisk bytes **Read** [guide](docs/guide.md)\n\n- first\n- second\n".utf8)
    )
    let text = try nonSourcePreviewFile(
        root: root,
        name: "notes.txt",
        bytes: Array("plain text\n".utf8)
    )
    let source = try nonSourcePreviewFile(
        root: root,
        name: "main.rs",
        bytes: Array("fn main() {}\n".utf8)
    )

    let controller = ReaderViewController()
    controller.loadViewIfNeeded()

    var outlines: [[OutlineFacet]] = []
    var sawPreviewDocumentClear = false
    controller.onOutlineChange = { outlines.append($0) }
    controller.onDocumentChange = { _, document in
        if document == nil { sawPreviewDocumentClear = true }
    }

    controller.display(source)
    var state = controller.selfTestPreviewState
    #expect(state.kind == nil)
    #expect(state.sourceVisible)
    #expect(controller.selfTestReadingHeightHeader.enabled)
    #expect(!controller.selfTestReadingHeightHeader.hidden)

    controller.display(markdown, languageMode: nil)
    state = controller.selfTestPreviewState
    #expect(state.kind == "Markdown")
    #expect(state.renderedText?.contains("Title") == true)
    // Blocks separate by paragraph spacing, not blank lines.
    #expect(state.renderedText?.contains("Title\ndisk bytes") == true)
    #expect(state.renderedText?.contains("•\tfirst\n•\tsecond") == true)
    #expect(state.renderedText?.contains("**") == false)
    #expect(state.linkCount == 1)
    let headingFont = try #require(controller.selfTestPreviewFont(at: "Title"))
    let bodyFont = try #require(controller.selfTestPreviewFont(at: "disk bytes"))
    let strongFont = try #require(controller.selfTestPreviewFont(at: "Read"))
    #expect(headingFont.pointSize > bodyFont.pointSize)
    #expect(strongFont.fontDescriptor.symbolicTraits.contains(.bold))
    #expect(state.editable == false)
    #expect(state.selectable == true)
    #expect(state.visible)
    #expect(state.accessibilityLabel == "Markdown preview")
    #expect(state.sourceVisible == false)
    #expect(controller.canFindInFile == false)
    #expect(controller.canFocusCurrentScope == false)
    // The caret sits in `# Title`, whose section folds.
    #expect(controller.canToggleFoldAtSelection == true)
    #expect(controller.currentReadingPosition() == nil)
    #expect(outlines.last == [])
    #expect(sawPreviewDocumentClear)
    #expect(!controller.selfTestReadingHeightHeader.enabled)
    #expect(controller.selfTestReadingHeightHeader.hidden)

    let captured = Array("# captured bytes\n".utf8)
    controller.display(
        markdown,
        snapshotID: SnapshotID(rawValue: UUID()),
        source: { _ in captured },
        languageMode: nil
    )
    #expect(controller.selfTestPreviewState.renderedText?.contains("captured bytes") == true)
    #expect(controller.selfTestPreviewState.renderedText?.contains("disk bytes") == false)
    #expect(controller.selfTestPreviewState.renderedText?.hasPrefix("#") == false)

    controller.display(text, languageMode: nil)
    state = controller.selfTestPreviewState
    #expect(state.kind == "Plain text")
    #expect(state.renderedText == "plain text\n")
    #expect(state.editable == false)
    #expect(state.selectable == true)

    controller.display(source)
    state = controller.selfTestPreviewState
    #expect(state.kind == nil)
    #expect(state.sourceVisible)
    #expect(state.previewVisible == false)
    #expect(controller.selfTestReadingHeightHeader.enabled)
    #expect(!controller.selfTestReadingHeightHeader.hidden)
}

@MainActor
@Test
func nonSourcePreviewHTMLUsesLockedDownNavigationAndCSP() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let html = try nonSourcePreviewFile(
        root: root,
        name: "page.html",
        bytes: Array("<html><head><title>Page</title></head><body><h1>HTML</h1></body></html>".utf8)
    )
    let controller = ReaderViewController()
    controller.loadViewIfNeeded()

    controller.display(html, languageMode: nil)
    let state = controller.selfTestPreviewState
    #expect(state.kind == "HTML")
    #expect(state.visible)
    #expect(state.accessibilityLabel == "HTML preview")
    #expect(state.htmlJavaScriptEnabled == false)
    #expect(state.htmlDataStorePersistent == false)
    #expect(state.htmlContentSecurityPolicy ==
        "default-src 'none'; style-src 'unsafe-inline'; img-src data:; object-src 'none'; "
        + "frame-src 'none'; connect-src 'none'; media-src 'none'; base-uri 'none'; form-action 'none'")
    #expect(controller.selfTestHTMLNavigationPolicy(for: .other, initialLoad: true) == .allow)
    #expect(controller.selfTestHTMLNavigationPolicy(for: .other) == .cancel)
    #expect(controller.selfTestHTMLNavigationPolicy(for: .linkActivated) == .cancel)
    #expect(controller.selfTestHTMLNavigationPolicy(for: .formSubmitted) == .cancel)
    #expect(controller.selfTestHTMLNavigationPolicy(for: .reload) == .cancel)
}

/// The page carries resolved colors: it loads again when they change, and for nothing else.
@MainActor
@Test
func htmlPreviewLoadsAgainOnlyWhenItsColorsChange() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let html = try nonSourcePreviewFile(root: root, name: "page.html", bytes: Array("<p>page</p>".utf8))
    let controller = ReaderViewController()
    controller.view.appearance = NSAppearance(named: .aqua)
    var settings = ReaderSettings()
    controller.apply(settings: settings)
    // Every load allows one navigation, and this uses it up.
    let loaded = { controller.selfTestHTMLNavigationPolicy(for: .other) == .allow }

    controller.display(html, languageMode: nil)
    #expect(loaded())
    settings.wrapLines.toggle()
    controller.apply(settings: settings)
    #expect(!loaded())
    controller.view.appearance = NSAppearance(named: .darkAqua)
    controller.apply(settings: settings)
    #expect(loaded())
}

@MainActor
@Test
func markdownPreviewActivatesItsAttributedLinkThroughReaderCallback() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let markdown = try nonSourcePreviewFile(
        root: root,
        name: "README.md",
        bytes: Array("[guide](docs/guide.md#install)\n".utf8)
    )
    let controller = ReaderViewController()
    controller.loadViewIfNeeded()
    var opened: [URL] = []
    var fragments: [String?] = []
    controller.onOpenPreviewLink = { opened.append($0); fragments.append($1) }

    controller.display(markdown, languageMode: nil)

    #expect(controller.selfTestActivatePreviewLink(at: 0))
    #expect(opened == [
        root.appendingPathComponent("docs/guide.md").standardizedFileURL
    ])
    #expect(fragments == ["install"])
}

@MainActor
@Test
func htmlPreviewSharesSecureInternalLinkDecisionWithDelegate() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let page = try nonSourcePreviewFile(
        root: root,
        name: "page.html",
        bytes: Array("<html><body>page</body></html>".utf8)
    )
    let guide = try nonSourcePreviewFile(
        root: root,
        name: "docs/guide.md",
        bytes: Array("guide".utf8)
    )
    let controller = ReaderViewController()
    controller.loadViewIfNeeded()
    var opened: [URL] = []
    controller.onOpenPreviewLink = { url, _ in opened.append(url) }
    controller.display(page, languageMode: nil)

    #expect(controller.selfTestHTMLNavigationPolicy(
        for: .other, to: page, initialLoad: true
    ) == .allow)
    let sameFileFragment = URL(string: "#section", relativeTo: page)!.absoluteURL
    #expect(controller.selfTestHTMLNavigationPolicy(
        for: .linkActivated, to: sameFileFragment
    ) == .allow)
    #expect(controller.selfTestHTMLNavigationPolicy(
        for: .linkActivated, to: guide
    ) == .cancel)
    #expect(opened == [guide.standardizedFileURL])
    #expect(controller.selfTestHTMLNavigationPolicy(
        for: .linkActivated, to: URL(string: "https://example.com")!
    ) == .cancel)
    #expect(controller.selfTestHTMLNavigationPolicy(
        for: .linkActivated, to: URL(string: "mailto:team@example.com")!
    ) == .cancel)
    #expect(controller.selfTestHTMLNavigationPolicy(
        for: .linkActivated, to: URL(string: "javascript:alert(1)")!
    ) == .cancel)
    #expect(opened == [guide.standardizedFileURL])
    let queriedFragment = URL(string: "page.html?reload=1#section")!
    #expect(controller.selfTestHTMLNavigationPolicy(
        for: .linkActivated, to: queriedFragment
    ) == .cancel)
    #expect(controller.selfTestHTMLNavigationPolicy(
        for: .formSubmitted, to: page
    ) == .cancel)
}

private func nonSourcePreviewTemporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightNonSourcePreview-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: true
    )
    return root
}

private func nonSourcePreviewFile(
    root: URL,
    name: String,
    bytes: [UInt8]
) throws -> URL {
    let file = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data(bytes).write(to: file)
    return file
}

@MainActor
@Test
func plainTextPreviewWrapUpdatesLiveAndOnReopenPreservingSelectionAndAnchor() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let contents = (0..<120).map { "row \($0) " + String(repeating: "wide 🧭 text ", count: 30) }
        .joined(separator: "\n")
    let file = try nonSourcePreviewFile(root: root, name: "notes.txt", bytes: Array(contents.utf8))
    let controller = ReaderViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    var settings = ReaderSettings()
    settings.wrapLines = false
    controller.apply(settings: settings)
    controller.display(file, languageMode: nil)
    controller.view.layoutSubtreeIfNeeded()
    let text = try #require(nonSourcePreviewTextView(in: controller.view, label: "Plain text preview"))
    let scroll = try #require(text.enclosingScrollView)
    let layout = try #require(text.layoutManager)
    let container = try #require(text.textContainer)
    #expect(scroll.hasHorizontalScroller)
    #expect(text.frame.width > scroll.contentSize.width)
    // The requested starts bisect the compass emoji's UTF-16 surrogate pair.
    // NSTextView expands them to composed-character boundaries before reflow.
    let requested = [NSValue(range: NSRange(location: 12, length: 30)),
                     NSValue(range: NSRange(location: 90, length: 17))]
    let selected = requested.map {
        NSValue(range: (contents as NSString).rangeOfComposedCharacterSequences(for: $0.rangeValue))
    }
    text.setSelectedRanges(requested, affinity: .upstream, stillSelecting: false)
    #expect(text.selectedRanges == selected)
    #expect(text.selectedRanges.count == 2)
    scroll.contentView.scroll(to: NSPoint(x: 80, y: 400))
    scroll.reflectScrolledClipView(scroll.contentView)
    let oldOrigin = scroll.contentView.bounds.origin
    let glyph = layout.glyphIndex(for: NSPoint(
        x: max(0, oldOrigin.x - text.textContainerOrigin.x),
        y: max(0, oldOrigin.y - text.textContainerOrigin.y)
    ), in: container)
    let character = layout.characterIndexForGlyph(at: glyph)
    let oldOffset = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        + text.textContainerOrigin.y - oldOrigin.y
    let font = try #require(text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)

    settings.wrapLines = true
    controller.apply(settings: settings)
    #expect(!scroll.hasHorizontalScroller)
    #expect(!text.isHorizontallyResizable)
    #expect(text.selectedRanges == selected)
    #expect(text.selectionAffinity == .upstream)
    #expect(scroll.contentView.bounds.minX == 0)
    let newGlyph = layout.glyphIndexForCharacter(at: character)
    let newOffset = layout.lineFragmentRect(forGlyphAt: newGlyph, effectiveRange: nil).minY
        + text.textContainerOrigin.y - scroll.contentView.bounds.minY
    #expect(abs(newOffset - oldOffset) < 2)
    #expect((text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont) == font)
    #expect(text.frame.width == scroll.contentSize.width)

    settings.wrapLines = false
    controller.apply(settings: settings)
    #expect(text.selectedRanges == selected)
    #expect(abs(scroll.contentView.bounds.minX - oldOrigin.x) < 2)
    controller.display(nil)
    controller.display(file, languageMode: nil)
    let reopened = try #require(nonSourcePreviewTextView(in: controller.view, label: "Plain text preview"))
    #expect(reopened.enclosingScrollView?.hasHorizontalScroller == true)
    #expect(reopened.isHorizontallyResizable)
    settings.wrapLines = true
    controller.apply(settings: settings)
    controller.display(nil)
    controller.display(file, languageMode: nil)
    let wrappedReopened = try #require(nonSourcePreviewTextView(in: controller.view, label: "Plain text preview"))
    #expect(wrappedReopened.enclosingScrollView?.hasHorizontalScroller == false)
    #expect(wrappedReopened.textContainer?.widthTracksTextView == true)
}

@MainActor
@Test
func markdownPreviewKeepsParagraphLayoutWhenPlainTextWrapChanges() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try nonSourcePreviewFile(root: root, name: "README.md", bytes: Array("# Heading\n\n- first item\n  - nested item\n\nA paragraph.\n".utf8))
    let controller = ReaderViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    controller.display(file, languageMode: nil)
    controller.view.layoutSubtreeIfNeeded()
    let text = try #require(nonSourcePreviewTextView(in: controller.view, label: "Markdown preview"))
    let before = try #require(text.textStorage?.copy() as? NSAttributedString)
    var settings = ReaderSettings()
    for wrap in [false, true, false] {
        settings.wrapLines = wrap
        controller.apply(settings: settings)
        #expect(text.textContainer?.widthTracksTextView == true)
        #expect(!text.isHorizontallyResizable)
        #expect(text.enclosingScrollView?.hasHorizontalScroller == false)
        before.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: before.length)) { value, range, _ in
            let after = text.textStorage?.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
            #expect((value as? NSParagraphStyle) == (after as? NSParagraphStyle))
        }
    }
}

@MainActor
private func nonSourcePreviewTextView(in view: NSView, label: String) -> NSTextView? {
    if let text = view as? NSTextView, text.accessibilityLabel() == label { return text }
    return view.subviews.lazy.compactMap { nonSourcePreviewTextView(in: $0, label: label) }.first
}

@MainActor
@Test
func plainTextPreviewResizePreservesVisibleCharacterAndSelection() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let contents = (0..<120).map { "row \($0) " + String(repeating: "wide 🧭 text ", count: 30) }
        .joined(separator: "\n")
    let file = try nonSourcePreviewFile(root: root, name: "resize.txt", bytes: Array(contents.utf8))
    let controller = ReaderViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    var settings = ReaderSettings()
    settings.wrapLines = true
    controller.apply(settings: settings)
    controller.display(file, languageMode: nil)
    controller.view.layoutSubtreeIfNeeded()
    let text = try #require(nonSourcePreviewTextView(in: controller.view, label: "Plain text preview"))
    let scroll = try #require(text.enclosingScrollView)
    let layout = try #require(text.layoutManager)
    let container = try #require(text.textContainer)
    let selected = [NSValue(range: NSRange(location: 0, length: 5)),
                    NSValue(range: NSRange(location: 6, length: 4))]
    text.setSelectedRanges(selected, affinity: .upstream, stillSelecting: false)
    #expect(text.selectedRanges == selected)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 1800))
    scroll.reflectScrolledClipView(scroll.contentView)

    for width: CGFloat in [420, 800] {
        layout.ensureLayout(for: container)
        let origin = scroll.contentView.bounds.origin
        let glyph = layout.glyphIndex(for: NSPoint(
            x: 0, y: origin.y - text.textContainerOrigin.y
        ), in: container)
        let character = layout.characterIndexForGlyph(at: glyph)
        let oldOffset = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
            + text.textContainerOrigin.y - origin.y
        let oldWidth = text.frame.width
        controller.view.setFrameSize(NSSize(width: width, height: 480))
        controller.view.layoutSubtreeIfNeeded()
        layout.ensureLayout(for: container)
        #expect(text.frame.width != oldWidth)
        #expect(abs(text.frame.width - scroll.contentSize.width) < 1)
        let newGlyph = layout.glyphIndexForCharacter(at: character)
        let newOffset = layout.lineFragmentRect(forGlyphAt: newGlyph, effectiveRange: nil).minY
            + text.textContainerOrigin.y - scroll.contentView.bounds.minY
        #expect(abs(newOffset - oldOffset) < 2)
        #expect(text.selectedRanges == selected)
        #expect(text.selectionAffinity == .upstream)
    }
}

@MainActor
@Test
func markdownHeadingFoldHidesOnlyItsSectionAndCopiesTheWholeText() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = "# One\n\nalpha\n\n## Inner\n\nbeta\n\n```sh\ncode\n```\n\n# Two\n\ngamma\n"
    let file = try nonSourcePreviewFile(root: root, name: "doc.md", bytes: Array(source.utf8))
    let controller = ReaderViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    controller.display(file, languageMode: nil)
    controller.view.layoutSubtreeIfNeeded()
    let text = try #require(nonSourcePreviewTextView(in: controller.view, label: "Markdown preview"))
    let full = text.string

    text.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(controller.toggleFoldAtSelection())
    #expect(text.string.contains("One") && text.string.contains("Two") && text.string.contains("gamma"))
    #expect(!text.string.contains("alpha") && !text.string.contains("Inner") && !text.string.contains("code"))

    text.selectAll(nil)
    NSPasteboard.general.clearContents()
    text.copy(nil)
    #expect(NSPasteboard.general.string(forType: .string) == full)

    // Jumping to a heading inside the fold opens it.
    #expect(controller.scrollPreview(toAnchor: "inner"))
    #expect(text.string == full)
}

@MainActor
@Test
func markdownPreviewKeepsFoldsAndScrollWhenANewSnapshotHasTheSameBytes() throws {
    _ = NSApplication.shared
    let root = try nonSourcePreviewTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let body = (0..<80).map { "line \($0)" }.joined(separator: "\n\n")
    let source = "# One\n\nalpha\n\n# Two\n\n\(body)\n"
    let file = try nonSourcePreviewFile(root: root, name: "doc.md", bytes: Array(source.utf8))
    let controller = ReaderViewController()
    controller.loadViewIfNeeded()
    controller.view.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    controller.display(file, snapshotID: SnapshotID(rawValue: UUID()), languageMode: nil)
    controller.view.layoutSubtreeIfNeeded()
    let text = try #require(nonSourcePreviewTextView(in: controller.view, label: "Markdown preview"))
    text.setSelectedRange(NSRange(location: 0, length: 0))
    #expect(controller.toggleFoldAtSelection())
    #expect(!text.string.contains("alpha"))
    let scroll = try #require(text.enclosingScrollView)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
    scroll.reflectScrolledClipView(scroll.contentView)
    let origin = scroll.contentView.bounds.origin
    #expect(origin.y > 0)

    // An index refresh: new snapshot, same bytes.
    controller.display(file, snapshotID: SnapshotID(rawValue: UUID()), languageMode: nil)
    let kept = try #require(nonSourcePreviewTextView(in: controller.view, label: "Markdown preview"))
    #expect(kept === text)
    #expect(!kept.string.contains("alpha"))
    #expect(kept.enclosingScrollView?.contentView.bounds.origin == origin)

    // Changed bytes still rebuild.
    controller.display(
        file,
        snapshotID: SnapshotID(rawValue: UUID()),
        source: { _ in Array("# Changed\n".utf8) },
        languageMode: nil
    )
    #expect(controller.selfTestPreviewState.renderedText?.contains("Changed") == true)
}

@MainActor
@Test
func remotePreviewReplacesPendingReadWithoutWaitingForItsReply() async throws {
    _ = NSApplication.shared
    let controller = ReaderViewController()
    controller.remoteGeneration = 1
    let first = URL(fileURLWithPath: "/remote/old.txt")
    let second = URL(fileURLWithPath: "/remote/new.txt")
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let events = AsyncStream<Bool>.makeStream()
    var iterator = events.stream.makeAsyncIterator()
    controller.display(first, source: { _ in
        events.continuation.yield(Thread.isMainThread)
        let released = release.wait(timeout: .now() + 10) == .success
        events.continuation.yield(released && Task.isCancelled)
        return Array("obsolete".utf8)
    }, languageMode: nil)
    let onMainThread = await iterator.next()
    try #require(onMainThread == false)
    controller.display(second, source: { _ in Array("new text".utf8) }, languageMode: nil)
    let deadline = ContinuousClock.now + .seconds(5)
    while controller.displayedFile != second && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(controller.selfTestPreviewState.renderedText?.contains("new text") == true)
    release.signal()
    let cancelled = await iterator.next()
    #expect(cancelled == true)
    await Task.yield()
    #expect(controller.displayedFile == second)
}
