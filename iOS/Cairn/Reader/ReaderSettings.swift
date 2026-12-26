import CodeInsightReaderCore
import SwiftUI
import UniformTypeIdentifiers

func readerString(_ key: String) -> String {
    NSLocalizedString(key, tableName: "Reader", comment: "")
}

private let themesFolder = URL.applicationSupportDirectory.appending(path: "Themes", directoryHint: .isDirectory)

private let initialThemes: Void = ThemeCatalog.reloadUserThemes(in: themesFolder)

func loadReaderSettings() -> CodeInsightReaderCore.ReaderSettings {
    _ = initialThemes
    return CodeInsightReaderCore.ReaderSettings(defaults: .standard).validatingThemes()
}

struct ReaderSettings: View {
    @State private var options = loadReaderSettings()
    @AppStorage("readerRevision") private var revision = 0
    @AppStorage("readerWrap") private var wrap = true
    @State private var importing = false
    @State private var failed = false

    var body: some View {
        Section(readerString("Reader")) {
            Picker(readerString("Theme"), selection: $options.theme) {
                ForEach(ThemeCatalog.entries, id: \.theme) { entry in
                    Text(readerString(entry.name)).tag(entry.theme)
                }
            }
            if options.theme == .auto {
                Picker(readerString("Light"), selection: $options.autoLightTheme) {
                    ForEach(ThemeCatalog.entries.filter { $0.variant == .light }, id: \.theme) { entry in
                        Text(readerString(entry.name)).tag(entry.theme)
                    }
                }
                Picker(readerString("Dark"), selection: $options.autoDarkTheme) {
                    ForEach(ThemeCatalog.entries.filter { $0.variant == .dark }, id: \.theme) { entry in
                        Text(readerString(entry.name)).tag(entry.theme)
                    }
                }
            }
            Button(readerString("Import base16 theme")) { importing = true }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.yaml]) { result in
                    guard let file = try? result.get() else { return }
                    importTheme(file)
                }
                .alert(readerString("Cannot import theme"), isPresented: $failed) {}
            Picker(readerString("Font"), selection: $options.codeFont) {
                Text(readerString("System")).tag(CodeFontSelection.systemMonospaced)
                ForEach(UIFont.familyNames.sorted(), id: \.self) { family in
                    if let name = UIFont.fontNames(forFamilyName: family).first {
                        Text(family).tag(CodeFontSelection.postScriptName(name))
                    }
                }
            }
            Stepper("\(readerString("Font size")) · \(Int(options.fontSize))",
                    value: $options.fontSize, in: 10...24)
            Stepper("\(readerString("Line spacing")) · \(options.lineHeightMultiple, specifier: "%.1f")×",
                    value: $options.lineHeightMultiple, in: 1...2, step: 0.1)
            Picker(readerString("Ligatures"), selection: $options.codeLigatures) {
                Text(readerString("System")).tag(CodeLigatureMode.fontDefault)
                Text(readerString("On")).tag(CodeLigatureMode.enabled)
                Text(readerString("Off")).tag(CodeLigatureMode.disabled)
            }
            Toggle(readerString("Wrap long lines"), isOn: $wrap)
            Toggle(readerString("Line navigator"), isOn: $options.overviewRuler)
            Toggle(readerString("Line numbers"), isOn: $options.lineNumbers)
            if options.lineNumbers { Toggle(readerString("Relative line numbers"), isOn: $options.relativeLineNumbers) }
            Toggle(readerString("Label long block endings"), isOn: $options.blockEndAnnotations)
            Toggle(readerString("Quiet syntax"), isOn: $options.quietSyntax)
            Toggle(readerString("Emphasize declarations"), isOn: $options.syntaxFormatting)
            Toggle(readerString("Proportional comments"), isOn: $options.humanistComments)
        }
        .onChange(of: options) { _, new in
            new.save(to: .standard)
            revision += 1
        }
    }

    private func importTheme(_ file: URL) {
        let active = file.startAccessingSecurityScopedResource()
        defer { if active { file.stopAccessingSecurityScopedResource() } }
        let target = themesFolder.appending(path: file.deletingPathExtension().lastPathComponent + ".yaml")
        let theme = CodeInsightReaderCore.ReaderSettings.Theme(rawValue: "base16:" + target.deletingPathExtension().lastPathComponent)
        do {
            guard ThemeCatalog.entry(for: theme) == nil,
                  let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 1_000_000
            else { failed = true; return }
            try FileManager.default.createDirectory(at: themesFolder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: target)
            ThemeCatalog.reloadUserThemes(in: themesFolder)
            guard ThemeCatalog.entry(for: theme) != nil else {
                try FileManager.default.removeItem(at: target)
                failed = true
                return
            }
            options.theme = theme
        } catch { failed = true }
    }
}
