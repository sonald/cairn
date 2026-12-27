import CodeInsightReaderCore
import Foundation
import Testing

@Test
func readerThemePaletteMeetsRequiredContrastRatios() {
    let entries = ThemeCatalog.entries.filter { $0.source != .user }
    #expect(entries.filter { $0.source == .bundled }.count == 10)
    for entry in entries {
        for quiet in [true, false] {
            var settings = ReaderSettings(theme: entry.theme)
            settings.quietSyntax = quiet
            let theme = ReaderTheme(settings: settings)
            let selection = "\(entry.theme.rawValue) quiet=\(quiet)"
            for isDark in [false, true] {
                let checks: [(String, UInt32, UInt32, Double)] = [
                    ("foreground/background", theme.palette(isDark: isDark).foreground, theme.palette(isDark: isDark).background, 4.5),
                    ("chromeSecondary/chrome", theme.palette(isDark: isDark).chromeSecondary, theme.palette(isDark: isDark).chrome, 4.5),
                    ("verified/chrome", theme.palette(isDark: isDark).verified, theme.palette(isDark: isDark).chrome, 4.5),
                    ("verified/mossSoft", theme.palette(isDark: isDark).verified, theme.palette(isDark: isDark).mossSoft, 4.5),
                    ("inferred/chrome", theme.palette(isDark: isDark).inferred, theme.palette(isDark: isDark).chrome, 4.5),
                    ("inferred/slateSoft", theme.palette(isDark: isDark).inferred, theme.palette(isDark: isDark).slateSoft, 4.5),
                    ("unresolved/chrome", theme.palette(isDark: isDark).unresolved, theme.palette(isDark: isDark).chrome, 4.5),
                    ("unresolved/rustSoft", theme.palette(isDark: isDark).unresolved, theme.palette(isDark: isDark).rustSoft, 4.5),
                    ("warning/chrome", theme.palette(isDark: isDark).warning, theme.palette(isDark: isDark).chrome, 4.5),
                    ("warning/amberSoft", theme.palette(isDark: isDark).warning, theme.palette(isDark: isDark).amberSoft, 4.5),
                    ("hist/histSoft", theme.palette(isDark: isDark).hist, theme.palette(isDark: isDark).histSoft, 4.5),
                    ("lineNumber/background", theme.palette(isDark: isDark).lineNumber, theme.palette(isDark: isDark).background, 3.0),
                    ("chromeTertiary/chrome", theme.palette(isDark: isDark).chromeTertiary, theme.palette(isDark: isDark).chrome, 3.0),
                ]
                let background = theme.palette(isDark: isDark).background
                let syntaxKinds: [HighlightKind] = [
                    .comment, .keyword, .string, .number, .functionName, .typeName, .property, .macro,
                ]
                let syntaxChecks = syntaxKinds.map {
                    ("\($0)/background", theme.palette(isDark: isDark).syntax($0), background, 3.0)
                }
                let slotChecks = (UInt8(1)...ReaderTheme.highlightSlotCount).map {
                    ("highlight\($0)/background", theme.palette(isDark: isDark).highlight(slot: $0), background, 1.15)
                }
                for (name, foreground, background, minimum) in checks + syntaxChecks + slotChecks {
                    let ratio = contrastRatio(foreground, background)
                    #expect(
                        ratio >= minimum,
                        "\(selection) isDark=\(isDark) \(name) ratio=\(ratio), minimum=\(minimum)"
                    )
                }
            }
        }
    }

    // Spot values the base16 mapping prototype produced (2026-10-09):
    // contrast alone would not catch a reversed blend or the wrong toning target.
    func mapped(_ id: String, quiet: Bool = true) -> ReaderTheme {
        var settings = ReaderSettings(theme: .init(rawValue: id))
        settings.quietSyntax = quiet
        return ReaderTheme(settings: settings)
    }
    #expect(mapped("base16:catppuccin-latte").palette(isDark: false).warning == 0x715E56)
    #expect(mapped("base16:catppuccin-latte").palette(isDark: false).syntax(.functionName) == 0x4C4F69)
    #expect(mapped("base16:solarized-light").palette(isDark: false).chromeSecondary == 0x576C73)
    // Nord tones toward base06, not its cyan base07.
    #expect(mapped("base16:nord").palette(isDark: true).inferred == 0x9FB8CF)
    #expect(mapped("base16:dracula").palette(isDark: true).unresolved == 0xFF7676)
    #expect(mapped("base16:nord", quiet: false).palette(isDark: true).syntax(.property) == 0xBF616A)
}

private func contrastRatio(_ first: UInt32, _ second: UInt32) -> Double {
    let lighter = max(relativeLuminance(first), relativeLuminance(second))
    let darker = min(relativeLuminance(first), relativeLuminance(second))
    return (lighter + 0.05) / (darker + 0.05)
}

private func relativeLuminance(_ rgb: UInt32) -> Double {
    let red = linearComponent(Double((rgb >> 16) & 0xff) / 255)
    let green = linearComponent(Double((rgb >> 8) & 0xff) / 255)
    let blue = linearComponent(Double(rgb & 0xff) / 255)
    return 0.2126 * red + 0.7152 * green + 0.0722 * blue
}

private func linearComponent(_ value: Double) -> Double {
    value <= 0.04045
        ? value / 12.92
        : pow((value + 0.055) / 1.055, 2.4)
}

@Test
func readerSettingsAdoptRedesignDefaultsOnceWhereOldDefaultsWereStored() throws {
    let suite = NSTemporaryDirectory() + "ReaderSettingsTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    // What every save before the redesign wrote: the old defaults, no revision.
    defaults.set(0.0, forKey: "reader.functionNameDelta")
    defaults.set(false, forKey: "reader.humanistComments")
    defaults.set(15.0, forKey: "reader.fontSize")
    let migrated = ReaderSettings(defaults: defaults)
    #expect(migrated.functionNameDelta == 4.5)
    #expect(migrated.humanistComments)
    #expect(migrated.typeNameDelta == 2)
    #expect(migrated.fontSize == 15)

    // A value the user changed away from the old default is kept.
    defaults.set(2.0, forKey: "reader.functionNameDelta")
    #expect(ReaderSettings(defaults: defaults).functionNameDelta == 2)

    // After one save the revision is recorded; a later explicit 0 / off sticks.
    var chosen = migrated
    chosen.functionNameDelta = 0
    chosen.humanistComments = false
    chosen.typeNameDelta = 5
    chosen.save(to: defaults)
    let reloaded = ReaderSettings(defaults: defaults)
    #expect(reloaded.functionNameDelta == 0)
    #expect(!reloaded.humanistComments)
    #expect(reloaded.typeNameDelta == 5)
    #expect(ReaderTheme(settings: reloaded).typeNameFontSize == 15 + 5)
}

@Test
func readerSettingsValidateStoredThemeIdsAndTheAutoPair() throws {
    let suite = NSTemporaryDirectory() + "ReaderSettingsTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let fresh = ReaderSettings(defaults: defaults)
    #expect(fresh.quietSyntax)
    #expect(fresh.autoLightTheme == .light)
    #expect(fresh.autoDarkTheme == .dark)

    var chosen = fresh
    chosen.theme = .init(rawValue: "base16:nord")
    chosen.autoLightTheme = .init(rawValue: "base16:catppuccin-latte")
    chosen.autoDarkTheme = .init(rawValue: "base16:catppuccin-mocha")
    chosen.quietSyntax = false
    chosen.save(to: defaults)
    #expect(ReaderSettings(defaults: defaults) == chosen)

    // A deleted theme file: the stored id is unknown, so Auto, saved back as Auto.
    defaults.set("base16:deleted", forKey: "reader.theme")
    // Slots: an unknown id, and a dark theme stored in the light slot.
    defaults.set("base16:also-deleted", forKey: "reader.theme.dark")
    defaults.set("base16:nord", forKey: "reader.theme.light")
    let reloaded = ReaderSettings(defaults: defaults)
    #expect(reloaded.theme == .auto)
    #expect(reloaded.autoLightTheme == .light)
    #expect(reloaded.autoDarkTheme == .dark)
    reloaded.save(to: defaults)
    #expect(defaults.string(forKey: "reader.theme") == "Auto")

    // Auto resolves through the pair: Latte under light, Mocha under dark.
    var auto = ReaderSettings()
    auto.autoLightTheme = .init(rawValue: "base16:catppuccin-latte")
    auto.autoDarkTheme = .init(rawValue: "base16:catppuccin-mocha")
    let theme = ReaderTheme(settings: auto)
    #expect(theme.variant == nil)
    #expect(theme.palette(isDark: false).background == 0xEFF1F5)
    #expect(theme.palette(isDark: true).background == 0x1E1E2E)
}
