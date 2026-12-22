import AppKit
import CodeInsightAppModel
import CodeInsightEngine
import CodeInsightReaderCore
import CodeInsightReaderUI
import CodeInsightExact
import Observation
import SwiftUI

/// Application-level trust list state for the Settings window: reads the
/// one shared registry instead of pinning some window's ExactCoordinator
/// (§6.4). The AppDelegate refreshes it after grant/revoke.
@MainActor
@Observable
final class TrustListModel {
    private(set) var repositories: [TrustedRepository] = []

    func refresh(from registry: TrustRegistry) async {
        repositories = await registry.trustedRepositories()
    }

    /// Synchronous replacement from a coordinator's already-refreshed
    /// snapshot.
    func replace(coordinator: ExactCoordinator) {
        repositories = coordinator.trustedRepositories
    }

    /// Synchronous replacement from an explicit list (self-test paths).
    func replace(_ repositories: [TrustedRepository]) {
        self.repositories = repositories
    }
}

/// Where users drop base16 `.yaml` themes: beside the session file.
@MainActor let userThemesFolder = AppModel.defaultSessionURL
    .deletingLastPathComponent()
    .appendingPathComponent("Themes", isDirectory: true)

/// Result of the app-level checkout directory clear (§8.4).
enum CheckoutClearOutcome: Equatable {
    case cleared
    case failed(String)

    var message: String? {
        switch self {
        case .cleared: localized("settings.cache.cleared")
        case .failed(let reason): reason
        }
    }
}

@MainActor
final class ReaderSettingsWindowController: NSWindowController, NSWindowDelegate {
    private let hostingController: NSHostingController<SettingsView>
    private let derivedDataStore: ReaderDerivedDataStore
    private let trustModel: TrustListModel
    let keyBindingsModel: KeyBindingSettingsModel
    private let onRevoke: @MainActor (URL) async -> Void
    private let onClearCache: @MainActor () async -> CheckoutClearOutcome
    private let checkoutSize: @MainActor () -> UInt64
    private let onChange: @MainActor (ReaderSettings) -> Void
    private(set) var currentSettings: ReaderSettings
    fileprivate var previewActive = true

    /// Production initializer: global operations stay application-owned.
    init(
        settings: ReaderSettings,
        derivedDataStore: ReaderDerivedDataStore = ReaderDerivedDataStore(),
        trustModel: TrustListModel,
        keyBindingsModel: KeyBindingSettingsModel? = nil,
        onRevoke: @escaping @MainActor (URL) async -> Void,
        onClearCache: @escaping @MainActor () async -> CheckoutClearOutcome,
        checkoutSize: @escaping @MainActor () -> UInt64 = { 0 },
        onChange: @escaping @MainActor (ReaderSettings) -> Void
    ) {
        currentSettings = settings
        self.derivedDataStore = derivedDataStore
        self.trustModel = trustModel
        let bindingsModel = keyBindingsModel
            ?? KeyBindingSettingsModel(table: KeyBindingTable(scheme: .default)) { _ in }
        self.keyBindingsModel = bindingsModel
        self.onRevoke = onRevoke
        self.onClearCache = onClearCache
        self.checkoutSize = checkoutSize
        self.onChange = onChange
        hostingController = NSHostingController(
            rootView: SettingsView(
                settings: settings,
                derivedDataStore: derivedDataStore,
                trustModel: trustModel,
                keyBindingsModel: bindingsModel,
                onRevoke: onRevoke,
                onClearCache: onClearCache,
                checkoutSize: checkoutSize,
                onChange: onChange
            )
        )
        let window = NSWindow(contentViewController: hostingController)
        window.title = localized("settings.title")
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
    }

    /// Test/single-coordinator initializer kept for existing coverage.
    /// The list seeds synchronously from the coordinator's in-memory
    /// snapshot; revoke/clear refresh it from the registry afterwards.
    convenience init(
        settings: ReaderSettings,
        exactCoordinator: ExactCoordinator,
        onRevoke: @escaping @MainActor (URL) async -> Void,
        onChange: @escaping @MainActor (ReaderSettings) -> Void
    ) {
        let trustModel = TrustListModel()
        trustModel.replace(coordinator: exactCoordinator)
        self.init(
            settings: settings,
            trustModel: trustModel,
            keyBindingsModel: KeyBindingSettingsModel(table: KeyBindingTable(scheme: .default)) { _ in },
            onRevoke: { url in
                await onRevoke(url)
                await trustModel.refresh(from: exactCoordinator.trustRegistry)
            },
            onClearCache: {
                do {
                    try await exactCoordinator.clearCheckouts()
                    return .cleared
                } catch {
                    return .failed(error.localizedDescription)
                }
            },
            checkoutSize: { exactCoordinator.checkoutDirectorySize },
            onChange: onChange
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func showWindow(_ sender: Any?) {
        ReaderFontResolver.shared.refreshIfNeeded()
        previewActive = true
        super.showWindow(sender)
        forEachReaderPreview { $0.needsLayout = true }
        window?.contentView?.needsLayout = true
    }

    func windowWillClose(_ notification: Notification) {
        // A recording must not outlive its window (K-R3.3).
        keyBindingsModel.endRecording()
        previewActive = false
        forEachReaderPreview { $0.cancelDerivedDataSubscription() }
    }

    private func forEachReaderPreview(_ action: (ReaderSettingsPreviewScrollView) -> Void) {
        func visit(_ view: NSView) {
            if let preview = view as? ReaderSettingsPreviewScrollView { action(preview) }
            view.subviews.forEach(visit)
        }
        if let content = window?.contentView { visit(content) }
    }

    /// Force the same deferred preview layout while testing retained closed windows.
    func selfTestLayoutReaderPreviews() {
        window?.contentView?.layoutSubtreeIfNeeded()
        forEachReaderPreview { $0.layout() }
    }

    func update(settings: ReaderSettings) {
        currentSettings = settings
        hostingController.rootView = SettingsView(
            settings: settings,
            derivedDataStore: derivedDataStore,
            trustModel: trustModel,
            keyBindingsModel: keyBindingsModel,
            onRevoke: onRevoke,
            onClearCache: onClearCache,
            checkoutSize: checkoutSize,
            onChange: onChange
        )
    }

    // MARK: Key bindings self-test read points (K0b)

    var selfTestVisualControlGeometry: (
        frames: [NSRect],
        existingFrames: [NSRect],
        visibleFrame: NSRect
    ) {
        guard let contentView = window?.contentView else {
            return ([], [], .zero)
        }
        func collect(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(collect)
        }
        // SwiftUI can expose virtual AX sliders without NSSlider subviews.
        // AX frames are screen coordinates; keep all geometry in content coordinates.
        func frame(_ element: AnyObject) -> NSRect {
            guard let window, let screenFrame = element.accessibilityFrame?() else {
                return .zero
            }
            return contentView.convert(window.convertFromScreen(screenFrame), from: nil)
        }
        let elements = selfTestReaderAccessibilityElements
        let visualSliders = elements.filter {
            $0.accessibilityRole?() == .slider
                && $0.accessibilityLabel?() != localized("settings.lineHeight")
        }
        let controlRoles: Set<NSAccessibility.Role> = [
            .slider, .button, .checkBox, .radioButton, .popUpButton, .incrementor, .textField,
        ]
        let existingControls = elements.filter { element in
            guard let role = element.accessibilityRole?(), controlRoles.contains(role) else {
                return false
            }
            return !visualSliders.contains { $0 === element }
        }
        let frames = visualSliders.map(frame)
        let visibleFrame = collect(contentView).compactMap { $0 as? NSScrollView }
            .map { $0.contentView.convert($0.contentView.bounds, to: contentView) }
            .first { visible in frames.first.map { visible.intersects($0) } ?? false }
            ?? contentView.bounds
        return (frames, existingControls.map(frame), visibleFrame)
    }

    var selfTestReaderToggleCount: Int {
        guard let contentView = window?.contentView else { return 0 }
        func collect(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(collect)
        }
        return collect(contentView).count { view in
            String(describing: type(of: view)) == "PlatformSwitch"
        }
    }

    static func selfTestEnableAccessibility() {
        NSApplication.shared.accessibilitySetValue(
            true, forAttribute: .init(rawValue: "AXEnhancedUserInterface")
        )
    }

    var selfTestReaderAccessibilityElements: [AnyObject] {
        // SwiftUI's virtual nodes implement the AX selectors without
        // declaring NSAccessibilityProtocol conformance.
        func collect(_ element: AnyObject) -> [AnyObject] {
            [element] + (element.accessibilityChildren?() ?? [])
                .flatMap { collect($0 as AnyObject) }
        }
        guard let contentView = window?.contentView else { return [] }
        return collect(contentView)
    }

    @discardableResult
    func selfTestPressReaderControl(_ label: String) -> Bool {
        let identifier = switch label {
        case "Advanced typography": "advancedTypography"
        case "Restore Reader Defaults": "restoreReaderDefaults"
        default: label
        }
        return selfTestReaderAccessibilityElements.filter {
            $0.accessibilityIdentifier?() == identifier
                || $0.accessibilityLabel?() == label || $0.accessibilityTitle?() == label
        }.contains { $0.accessibilityPerformPress?() ?? false }
    }
}

private struct SettingsView: View {
    let settings: ReaderSettings
    let derivedDataStore: ReaderDerivedDataStore
    let trustModel: TrustListModel
    @Bindable var keyBindingsModel: KeyBindingSettingsModel
    let onRevoke: @MainActor (URL) async -> Void
    let onClearCache: @MainActor () async -> CheckoutClearOutcome
    let checkoutSize: @MainActor () -> UInt64
    let onChange: @MainActor (ReaderSettings) -> Void
    @State private var cacheMessage: String? = nil
    @State private var confirmsCacheClear = false

    /// The checkout directories' current size; a clear's outcome message
    /// replaces it until the window is rebuilt.
    private var cacheDescription: String {
        if let cacheMessage { return cacheMessage }
        // Measuring walks every checkout file, and each Reader-tab slider
        // tick rebuilds this view; switching tabs re-renders it.
        guard keyBindingsModel.selectedTab == .exact else { return "" }
        return localizedFormat(
            "settings.cache.description",
            ByteCountFormatter.string(fromByteCount: Int64(checkoutSize()), countStyle: .file)
        )
    }

    var body: some View {
        TabView(selection: $keyBindingsModel.selectedTab) {
            ReaderSettingsView(settings: settings, derivedDataStore: derivedDataStore, onChange: onChange)
                .tabItem { Label(localized("settings.reader"), systemImage: "textformat") }
                .tag(KeyBindingSettingsModel.Tab.reader)
            VStack(spacing: 12) {
                TrustSettingsView(
                    trustModel: trustModel,
                    onRevoke: onRevoke
                )
                Divider()
                HStack {
                    Text(cacheDescription)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(localized("settings.cache.clear")) {
                        confirmsCacheClear = true
                    }
                    .confirmationDialog(
                        localized("settings.cache.confirm"),
                        isPresented: $confirmsCacheClear,
                        titleVisibility: .visible
                    ) {
                        Button(localized("settings.clear"), role: .destructive) {
                            Task {
                                // App-level clear: stops every project's
                                // Exact work before deleting (§8.4).
                                cacheMessage = await onClearCache().message
                            }
                        }
                        Button(localized("settings.cancel"), role: .cancel) {}
                    } message: {
                        Text(
                            localized("settings.cache.warning")
                        )
                    }
                }
            }
            .tabItem { Label(localized("settings.exact"), systemImage: "checkmark.shield") }
            .tag(KeyBindingSettingsModel.Tab.exact)
            AISettingsView()
                .tabItem { Label(localized("settings.ai"), systemImage: "sparkle.magnifyingglass") }
                .tag(KeyBindingSettingsModel.Tab.ai)
            KeybindingsSettingsView(model: keyBindingsModel)
                .tabItem { Label(localized("settings.keybindings"), systemImage: "keyboard") }
                .tag(KeyBindingSettingsModel.Tab.keybindings)
        }
        .padding()
        .frame(width: 640, height: 640)
    }
}

private struct ReaderSettingsView: View {
    let derivedDataStore: ReaderDerivedDataStore
    let suppliedSettings: ReaderSettings
    @State private var settings: ReaderSettings
    @State private var showsAdvancedTypography = false
    @State private var fontNames: [String] = []
    @State private var fontEnvironmentRevision: UInt64 = 0
    let onChange: @MainActor (ReaderSettings) -> Void

    init(
        settings: ReaderSettings,
        derivedDataStore: ReaderDerivedDataStore,
        onChange: @escaping @MainActor (ReaderSettings) -> Void
    ) {
        self.derivedDataStore = derivedDataStore
        suppliedSettings = settings
        _settings = State(initialValue: settings)
        self.onChange = onChange
    }

    var body: some View {
        VStack(spacing: 12) {
            ScrollViewReader { proxy in
                Form {
                    themeControls
                    Stepper(
                        localizedFormat("settings.fontSize", settings.fontSize),
                        value: $settings.fontSize,
                        in: ReaderSettings.fontSizeRange,
                        step: 1
                    )
                    valueControl(
                        localized("settings.lineHeight"),
                        value: $settings.lineHeightMultiple,
                        range: ReaderSettings.lineHeightRange,
                        step: 0.05
                    )
                    // Source Insight hierarchy: definitions read as headings.
                    Stepper(
                        localizedFormat("settings.functionSize", settings.functionNameDelta),
                        value: $settings.functionNameDelta,
                        in: ReaderSettings.functionNameDeltaRange,
                        step: 0.5
                    )
                    .accessibilityIdentifier("functionNameSize")
                    Stepper(
                        localizedFormat("settings.typeSize", settings.typeNameDelta),
                        value: $settings.typeNameDelta,
                        in: ReaderSettings.typeNameDeltaRange,
                        step: 0.5
                    )
                    .accessibilityIdentifier("typeNameSize")
                    Toggle(localized("settings.comments"), isOn: $settings.humanistComments)
                    Toggle(localized("settings.wrap"), isOn: $settings.wrapLines)
                    Toggle(localized("settings.lineNumbers"), isOn: $settings.lineNumbers)
                    Toggle(localized("settings.relativeLineNumbers"), isOn: $settings.relativeLineNumbers)
                        .disabled(!settings.lineNumbers)
                        .help(localized("settings.relativeLineNumbers.help"))
                    Toggle(localized("settings.hoverDocs"), isOn: $settings.hoverDocs)
                        .help(localized("settings.hoverDocs.help"))
                    Toggle(localized("settings.historyClock"), isOn: $settings.historyClock)
                        .help(localized("settings.historyClock.help"))
                    Toggle(localized("settings.blockEndAnnotations"), isOn: $settings.blockEndAnnotations)
                        .help(localized("settings.blockEndAnnotations.help"))
                    Toggle(localized("settings.indentGuides"), isOn: $settings.indentGuides)
                        .help(localized("settings.indentGuides.help"))
                    Stepper(
                        localizedFormat("settings.tabWidth", Int64(settings.tabWidth)),
                        value: $settings.tabWidth,
                        in: ReaderSettings.tabWidthRange
                    )
                    .help(localized("settings.tabWidth.help"))
                    Toggle(localized("settings.overviewRuler"), isOn: $settings.overviewRuler)
                        .help(localized("settings.overviewRuler.help"))
                    Toggle(localized("settings.overviewChangeAge"), isOn: $settings.overviewChangeAge)
                        .disabled(!settings.overviewRuler)
                        .help(localized("settings.overviewChangeAge.help"))
                    Toggle(localized("settings.querySuggestions"), isOn: $settings.showQuerySuggestions)
                    fontControls

                    DisclosureGroup(localized("settings.advanced"), isExpanded: $showsAdvancedTypography) {
                        valueControl(
                            localized("settings.parameterOpacity"),
                            value: $settings.parameterReferenceAlpha,
                            range: ReaderSettings.parameterReferenceAlphaRange,
                            step: 0.01
                        )
                        valueControl(
                            localized("settings.gutterOpacity"),
                            value: $settings.declarationMarkerAlpha,
                            range: ReaderSettings.declarationMarkerAlphaRange,
                            step: 0.01
                        )
                        valueControl(
                            localized("settings.functionWeight"),
                            value: $settings.functionDeclarationFontWeight,
                            range: ReaderSettings.functionDeclarationFontWeightRange,
                            step: 0.05
                        )
                        valueControl(
                            localized("settings.constantWeight"),
                            value: $settings.declarationEmphasisFontWeight,
                            range: ReaderSettings.declarationEmphasisFontWeightRange,
                            step: 0.05
                        )
                        Toggle(localized("settings.syntax"), isOn: $settings.syntaxFormatting)
                    }
                    .accessibilityIdentifier("advancedTypography")
                    .accessibilityLabel(localized("settings.advanced"))
                    .accessibilityAction { showsAdvancedTypography.toggle() }
                    .id("advancedTypography")
                }
                .formStyle(.grouped)
                .onChange(of: showsAdvancedTypography) { _, expanded in
                    if expanded { proxy.scrollTo("advancedTypography", anchor: .top) }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(localized("settings.preview")).font(.headline)
                    Spacer()
                    Text(localized("settings.preview.hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ReaderSettingsPreview(settings: settings, fontEnvironmentRevision: fontEnvironmentRevision, derivedDataStore: derivedDataStore)
                    .frame(height: 180)
                    .overlay(Rectangle().stroke(Color(nsColor: .separatorColor), lineWidth: 1))
            }
            HStack {
                Spacer()
                Button(localized("settings.restore")) { settings = ReaderSettings() }
                    .accessibilityIdentifier("restoreReaderDefaults")
                    .disabled(settings == ReaderSettings())
            }
        }
        .padding(12)
        .onAppear {
            ReaderFontResolver.shared.refreshIfNeeded()
            updateFontList()
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerFontEnvironmentDidChange)) { _ in
            updateFontList()
        }
        .onChange(of: suppliedSettings) { _, value in settings = value }
        .onChange(of: settings) { _, value in
            if value != suppliedSettings { onChange(value) }
        }
    }

    @ViewBuilder
    private var themeControls: some View {
        let entries = ThemeCatalog.entries
        Picker(localized("settings.theme"), selection: $settings.theme) {
            themeOptions(entries)
        }
        if settings.theme == .auto {
            Picker(localized("settings.theme.autoLight"), selection: $settings.autoLightTheme) {
                themeOptions(entries.filter { $0.variant == .light })
            }
            Picker(localized("settings.theme.autoDark"), selection: $settings.autoDarkTheme) {
                themeOptions(entries.filter { $0.variant == .dark })
            }
        }
        Toggle(localized("settings.theme.quietSyntax"), isOn: $settings.quietSyntax)
        Button(localized("settings.theme.openFolder")) {
            try? FileManager.default.createDirectory(at: userThemesFolder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(userThemesFolder)
        }
    }

    /// Built-in, bundled and user themes as three picker sections.
    @ViewBuilder
    private func themeOptions(_ entries: [ThemeEntry]) -> some View {
        let groups: [(String, ThemeEntry.Source)] = [
            (localized("settings.theme.builtIn"), .builtIn),
            (localized("settings.theme.bundled"), .bundled),
            (localized("settings.theme.user"), .user),
        ]
        ForEach(groups, id: \.0) { title, source in
            let members = entries.filter { $0.source == source }
            if !members.isEmpty {
                Section(title) {
                    ForEach(members, id: \.theme) { entry in
                        Text(source == .builtIn ? localized("settings.theme.\(entry.theme.rawValue)") : entry.name)
                            .tag(entry.theme)
                    }
                }
            }
        }
    }

    private var fontControls: some View {
        // Reading the revision makes diagnostics refresh even when settings are unchanged.
        let _ = fontEnvironmentRevision
        let resolved = ReaderFontResolver.shared.resolve(theme: ReaderTheme(settings: settings))
        let displayNames = Dictionary(uniqueKeysWithValues: fontNames.map {
            ($0, NSFont(name: $0, size: 13)?.displayName ?? $0)
        })
        let duplicateLabels = Set(Dictionary(grouping: displayNames.values, by: { $0 })
            .filter { $0.value.count > 1 }.keys)
        return Section {
            Picker(localized("settings.codeFont"), selection: $settings.codeFont) {
                Text(localized("settings.codeFont.system")).tag(CodeFontSelection.systemMonospaced)
                ForEach(fontNames, id: \.self) { name in
                    let label = displayNames[name] ?? name
                    Text(duplicateLabels.contains(label) ? name : label)
                        .tag(CodeFontSelection.postScriptName(name))
                }
                if case .postScriptName(let name) = settings.codeFont, !fontNames.contains(name) {
                    Text(name).tag(CodeFontSelection.postScriptName(name))
                }
            }
            .accessibilityIdentifier("codeFont")
            .accessibilityLabel(localized("settings.codeFont"))
            Picker(localized("settings.codeLigatures"), selection: $settings.codeLigatures) {
                ForEach(CodeLigatureMode.allCases, id: \.self) { mode in
                    Text(localized("settings.codeLigatures.\(mode.rawValue)")).tag(mode)
                }
            }
            .accessibilityIdentifier("codeLigatures")
            .accessibilityLabel(localized("settings.codeLigatures"))
            Text(localizedFormat("settings.codeFont.actual", resolved.actualPostScriptName))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("resolvedCodeFont")
            if resolved.fallbackReason != nil, let requested = resolved.requestedPostScriptName {
                Text(localizedFormat("settings.codeFont.missing", requested))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(localized("settings.codeLigatures.unverified"))
                .font(.caption).foregroundStyle(.secondary)
            Button(localized("settings.codeFont.refresh")) {
                ReaderFontResolver.shared.refresh()
            }
            .accessibilityIdentifier("refreshCodeFonts")
        }
    }

    private func updateFontList() {
        fontNames = (NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? [])
            .filter { NSFont(name: $0, size: 13) != nil }
            .sorted { lhs, rhs in
                let order = (NSFont(name: lhs, size: 13)?.displayName ?? lhs)
                    .localizedStandardCompare(NSFont(name: rhs, size: 13)?.displayName ?? rhs)
                return order == .orderedSame
                    ? lhs.localizedStandardCompare(rhs) == .orderedAscending
                    : order == .orderedAscending
            }
        fontEnvironmentRevision = ReaderFontResolver.shared.fontEnvironmentRevision
    }

    private func valueControl(
        _ label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        HStack {
            Text(label)
                .frame(width: 190, alignment: .leading)
                .accessibilityHidden(true)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(label)
                .accessibilityValue(value.wrappedValue.formatted(
                    .number.precision(.fractionLength(2))
                ))
            Text(value.wrappedValue, format: .number.precision(.fractionLength(2)))
                .monospacedDigit()
                .frame(width: 40, alignment: .trailing)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct ReaderSettingsPreview: NSViewRepresentable {
    let settings: ReaderSettings
    let fontEnvironmentRevision: UInt64
    let derivedDataStore: ReaderDerivedDataStore
    fileprivate static let document: ReaderDocument = {
        let plain = ReaderDocument(bytes: Array("""
            // Operators: != !== -> => <= >= :: .. ... ===
            const MAX_VISITS: usize = 3;
            struct NameCache { names: Vec<String> }

            fn greet(name: &str, count: usize) -> String {
                let message = format!("Hello, {} — welcome back to your reading workspace", name);
                if count != MAX_VISITS && count <= 3 { println!("{} != !== -> => <= >= :: .. ... ===", message); }
                message
            }
            """.utf8))
        return (try? DocumentLoader().loadSyntax(for: plain)) ?? plain
    }()

    func makeNSView(context: Context) -> ReaderSettingsPreviewScrollView {
        ReaderSettingsPreviewScrollView(settings: settings, document: Self.document, derivedDataStore: derivedDataStore)
    }

    func updateNSView(_ scrollView: ReaderSettingsPreviewScrollView, context: Context) {
        scrollView.apply(settings: settings)
    }
}

private final class ReaderSettingsPreviewScrollView: NSScrollView {
    var selfTestDrawCount: Int { reader.backgroundDrawCount }
    private let reader: ReaderTextView
    private let document: ReaderDocument
    private var settings: ReaderSettings
    private var displayed = false
    private var displayGeneration: UInt64 = 0
    private var previewActive: Bool {
        (window?.windowController as? ReaderSettingsWindowController)?.previewActive == true
    }

    init(settings: ReaderSettings, document: ReaderDocument, derivedDataStore: ReaderDerivedDataStore) {
        reader = ReaderTextView(settings: settings, derivedDataStore: derivedDataStore)
        self.settings = settings
        self.document = document
        super.init(frame: .zero)
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        documentView = reader.view
        reader.view.setAccessibilityLabel(localized("settings.preview.accessibility"))
        reader.onIdentifierPreparationChanged = { [weak reader] state in
            let notice = readerIdentifierPreparationNotice(state)
            reader?.view.setAccessibilityHelp(notice)
            reader?.view.toolTip = notice
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func cancelDerivedDataSubscription() {
        displayGeneration &+= 1
        reader.stopPendingReaderWork()
        displayed = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelDerivedDataSubscription() }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard !displayed, previewActive, !contentView.bounds.isEmpty else { return }
        displayed = true
        let generation = displayGeneration
        // Finish the first AppKit layout before installing TextKit's viewport styles.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.previewActive, self.displayGeneration == generation else { return }
            reader.view.frame = NSRect(origin: .zero, size: contentView.bounds.size)
            reader.configureGutter(in: self, lineNumbers: settings.lineNumbers)
            reader.display(document: document)
            scrollToBeginning()
            reader.view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            reader.apply(settings: settings)
        }
    }

    func apply(settings: ReaderSettings) {
        self.settings = settings
        guard displayed, previewActive else { return }
        let wasAtBeginning = abs(contentView.bounds.minX + contentView.contentInsets.left) < 0.5
            && abs(contentView.bounds.minY + contentView.contentInsets.top) < 0.5
        reader.apply(settings: settings)
        if wasAtBeginning { scrollToBeginning() }
    }

    private func scrollToBeginning() {
        contentView.scroll(to: NSPoint(
            x: -contentView.contentInsets.left,
            y: -contentView.contentInsets.top
        ))
        reflectScrolledClipView(contentView)
    }
}

struct TrustSettingsView: View {
    @Bindable var trustModel: TrustListModel
    let onRevoke: @MainActor (URL) async -> Void
    @State private var confirmRevokeRepository: TrustedRepository? = nil

    var body: some View {
        Group {
            if trustModel.repositories.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text(localized("settings.trust.empty"))
                        .font(.headline)
                    Text(localized("settings.trust.hint"))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(trustModel.repositories) { repository in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(trustedName(repository.path))
                                .font(.system(.body, design: .monospaced))
                                .lineLimit(2)
                            Text(repository.grantedAt, format: .dateTime
                                .year().month().day().hour().minute())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(localized("settings.trust.revoke")) {
                            confirmRevokeRepository = repository
                        }
                        .confirmationDialog(
                            localized("settings.trust.confirm"),
                            isPresented: Binding(
                                get: { confirmRevokeRepository == repository },
                                set: { if !$0 { confirmRevokeRepository = nil } }
                            ),
                            titleVisibility: .visible
                        ) {
                            Button(localized("settings.trust.revoke"), role: .destructive) {
                                Task {
                                    await onRevoke(URL(
                                        fileURLWithPath: repository.path,
                                        isDirectory: true
                                    ))
                                }
                            }
                            Button(localized("settings.cancel"), role: .cancel) {}
                        } message: {
                            Text(
                                localizedFormat("settings.trust.warning", trustedName(repository.path))
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

/// A remote project's trust entry is keyed by its placeholder; show the
/// `host:/path` it stands for.
private func trustedName(_ path: String) -> String {
    RemoteOrigin(placeholder: URL(fileURLWithPath: path, isDirectory: true))?.displayName ?? path
}
