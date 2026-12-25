import AppKit
import XCTest
@testable import DifKit

/// The monospace faces that can be picked in Settings for code and for terminals.
final class FontTests: XCTestCase {
    private let missing = "No Such Font 4F2A"

    func testPicksTheRegularFaceOfAFamily() {
        XCTAssertEqual(MonospaceFonts.font(family: "Menlo", size: 12).fontName, "Menlo-Regular")
        XCTAssertEqual(MonospaceFonts.font(family: "Menlo", size: 15).pointSize, 15)
    }

    /// A family picked once and uninstalled since draws in the default face, not in whatever the system substitutes.
    func testAMissingFamilyFallsBackToTheDefaultFace() {
        XCTAssertNil(MonospaceFonts.regular(missing, size: 12))
        XCTAssertEqual(MonospaceFonts.font(family: missing, size: 12).fontName, MonospaceFonts.font(family: nil, size: 12).fontName)
    }

    func testListsOnlyFacesWhoseCharactersShareOneWidth() {
        let installed = MonospaceFonts.installed()
        XCTAssertTrue(installed.contains("Menlo"))
        XCTAssertTrue(installed.contains("Courier New"))
        XCTAssertFalse(installed.contains("Helvetica"))
        XCTAssertFalse(installed.contains { $0.hasPrefix(".") }, "hidden system faces are not offered")
        XCTAssertEqual(installed, installed.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        XCTAssertTrue(MonospaceFonts.isMonospaced(NSFont(name: "Menlo-Regular", size: 12)!))
        XCTAssertFalse(MonospaceFonts.isMonospaced(NSFont(name: "Helvetica", size: 12)!))
    }

    /// The canvas lays text out again only when its font changes, so a new face must count as a change.
    func testCodeFontsDifferByFaceAndSize() {
        XCTAssertEqual(CodeFont(size: 12, family: "Menlo"), CodeFont(size: 12, family: "Menlo"))
        XCTAssertNotEqual(CodeFont(size: 12, family: "Menlo"), CodeFont(size: 12, family: "Courier New"))
        XCTAssertNotEqual(CodeFont(size: 12, family: "Menlo"), CodeFont(size: 13, family: "Menlo"))
        XCTAssertEqual(CodeFont(size: 12, family: missing), CodeFont(size: 12))
    }

    func testBoldAndItalicVariantsExistAndPreserveMetrics() {
        let menlo = CodeFont(size: 13, family: "Menlo")
        XCTAssertTrue(CTFontGetSymbolicTraits(menlo.boldFont).contains(.traitBold))
        XCTAssertTrue(CTFontGetSymbolicTraits(menlo.italicFont).contains(.traitItalic))
        let biTraits = CTFontGetSymbolicTraits(menlo.boldItalicFont)
        XCTAssertTrue(biTraits.contains(.traitBold) && biTraits.contains(.traitItalic))
        XCTAssertEqual(CTFontGetSize(menlo.boldFont), 13)
        XCTAssertEqual(CTFontGetSize(menlo.italicFont), 13)
        XCTAssertEqual(CTFontGetSize(menlo.boldItalicFont), 13)
        XCTAssertEqual(menlo.ctFont(bold: false, italic: false), menlo.regularFont)
        XCTAssertEqual(menlo.ctFont(bold: true, italic: false), menlo.boldFont)
        XCTAssertEqual(menlo.ctFont(bold: false, italic: true), menlo.italicFont)
        XCTAssertEqual(menlo.ctFont(bold: true, italic: true), menlo.boldItalicFont)

        // Faces that lack native italic (e.g. Monaco) still produce valid CTFonts and keep line metrics identical.
        let monaco = CodeFont(size: 14, family: "Monaco")
        XCTAssertEqual(monaco.lineHeight, (14.0 * 1.5).rounded())
        XCTAssertGreaterThan(monaco.charWidth, 0)
        XCTAssertEqual(CTFontGetSize(monaco.boldFont), 14)
        XCTAssertEqual(CTFontGetSize(monaco.italicFont), 14)
        XCTAssertEqual(CTFontGetSize(monaco.boldItalicFont), 14)

        let defaultFont = CodeFont(size: 12)
        XCTAssertEqual(CTFontGetSize(defaultFont.boldFont), 12)
        XCTAssertEqual(CTFontGetSize(defaultFont.italicFont), 12)
        XCTAssertEqual(CTFontGetSize(defaultFont.boldItalicFont), 12)
    }

    func testCodeFontWeightPropertiesAndStyleParsing() {
        let weights = CodeFontWeight.allCases
        XCTAssertEqual(weights.count, 9)
        XCTAssertEqual(weights.map(\.title), [
            "Thin", "ExtraLight", "Light", "Regular", "Medium", "SemiBold", "Bold", "ExtraBold", "Black",
        ])
        XCTAssertEqual(weights.map(\.cssWeight), [100, 200, 300, 400, 500, 600, 700, 800, 900])
        XCTAssertEqual(weights.map(\.appKitWeight), [2, 3, 4, 5, 6, 8, 9, 10, 11])
        for i in 1..<weights.count {
            XCTAssertGreaterThan(weights[i].ctWeightTrait, weights[i - 1].ctWeightTrait)
        }

        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Thin"), .thin)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Thin Italic"), .thin)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "ExtraLight"), .extraLight)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "UltraLight Oblique"), .extraLight)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Light"), .light)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Regular"), .regular)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Italic"), .regular)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Book"), .regular)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Medium"), .medium)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "SemiBold"), .semiBold)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Semibold Italic"), .semiBold)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "DemiBold"), .semiBold)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Bold"), .bold)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "ExtraBold Italic"), .extraBold)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Heavy"), .extraBold)
        XCTAssertEqual(MonospaceFonts.parseWeight(fromStyle: "Black"), .black)
        XCTAssertNil(MonospaceFonts.parseWeight(fromStyle: "Retina"))
    }

    @MainActor
    func testSettingsTypographyPersistence() {
        let suiteName = "FontTests.Typography.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = Settings(defaults: defaults)
        XCTAssertEqual(fresh.codeFontMainWeight, .regular)
        XCTAssertEqual(fresh.codeFontBoldWeight, .bold)
        XCTAssertTrue(fresh.codeFontLigatures)

        fresh.codeFontMainWeight = .thin
        fresh.codeFontBoldWeight = .extraBold
        fresh.codeFontLigatures = false
        fresh.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.codeFontMainWeight, .thin)
        XCTAssertEqual(reloaded.codeFontBoldWeight, .extraBold)
        XCTAssertFalse(reloaded.codeFontLigatures)

        let codeFont = CodeFont.current(reloaded)
        XCTAssertEqual(codeFont.mainWeight, .thin)
        XCTAssertEqual(codeFont.boldWeight, .extraBold)
        XCTAssertFalse(codeFont.ligatures)
    }

    func testCodeFontEqualityDetectsTypographyChanges() {
        let base = CodeFont(size: 13, family: "Menlo", mainWeight: .regular, boldWeight: .bold, ligatures: true)
        XCTAssertEqual(base, CodeFont(size: 13, family: "Menlo", mainWeight: .regular, boldWeight: .bold, ligatures: true))
        XCTAssertNotEqual(base, CodeFont(size: 13, family: "Menlo", mainWeight: .thin, boldWeight: .bold, ligatures: true))
        XCTAssertNotEqual(base, CodeFont(size: 13, family: "Menlo", mainWeight: .regular, boldWeight: .extraBold, ligatures: true))
        XCTAssertNotEqual(base, CodeFont(size: 13, family: "Menlo", mainWeight: .regular, boldWeight: .bold, ligatures: false))
    }

    func testSystemMonospaceResolvesDistinctWeightsAndItalics() {
        let font = CodeFont(size: 13, family: ".SFNSMono", mainWeight: .thin, boldWeight: .extraBold, ligatures: true)
        let regPS = CTFontCopyPostScriptName(font.regularFont) as String
        let boldPS = CTFontCopyPostScriptName(font.boldFont) as String
        let italPS = CTFontCopyPostScriptName(font.italicFont) as String
        let biPS = CTFontCopyPostScriptName(font.boldItalicFont) as String

        XCTAssertNotEqual(regPS, boldPS)
        XCTAssertNotEqual(italPS, biPS)

        let regWeight = ctWeightTrait(of: font.regularFont)
        let boldWeight = ctWeightTrait(of: font.boldFont)
        XCTAssertGreaterThan(boldWeight, regWeight)

        let lightBold = CodeFont(size: 13, family: ".SFNSMono", mainWeight: .light, boldWeight: .bold)
        XCTAssertGreaterThan(ctWeightTrait(of: lightBold.boldFont), ctWeightTrait(of: lightBold.regularFont))
        XCTAssertGreaterThan(ctWeightTrait(of: font.boldFont), ctWeightTrait(of: lightBold.boldFont))
    }

    func testInstalledMultiWeightFamiliesResolveExactWeights() {
        let installed = MonospaceFonts.installed()
        if installed.contains("Maple Mono") {
            let maple = CodeFont(size: 13, family: "Maple Mono", mainWeight: .thin, boldWeight: .extraBold, ligatures: true)
            XCTAssertEqual(CTFontCopyPostScriptName(maple.regularFont) as String, "MapleMono-Thin")
            XCTAssertEqual(CTFontCopyPostScriptName(maple.boldFont) as String, "MapleMono-ExtraBold")
            XCTAssertEqual(CTFontCopyPostScriptName(maple.italicFont) as String, "MapleMono-ThinItalic")
            XCTAssertEqual(CTFontCopyPostScriptName(maple.boldItalicFont) as String, "MapleMono-ExtraBoldItalic")
            XCTAssertGreaterThan(ctWeightTrait(of: maple.boldFont), ctWeightTrait(of: maple.regularFont))

            let weights = MonospaceFonts.availableWeights(for: "Maple Mono")
            XCTAssertTrue(weights.contains(.thin))
            XCTAssertTrue(weights.contains(.regular))
            XCTAssertTrue(weights.contains(.bold))
            XCTAssertTrue(weights.contains(.extraBold))
        }

        // Check every installed multi-weight family resolves its lightest and heaviest weights distinctly.
        for family in installed {
            let weights = MonospaceFonts.availableWeights(for: family)
            guard let lightest = weights.first, let heaviest = weights.last, lightest != heaviest else { continue }
            // Skip single-weight families that fell back to allCases.
            let members = MonospaceFonts.familyMembers(of: family).filter { !$0.isItalic }
            guard members.count > 1 else { continue }

            let font = CodeFont(size: 13, family: family, mainWeight: lightest, boldWeight: heaviest)
            let regPS = CTFontCopyPostScriptName(font.regularFont) as String
            let boldPS = CTFontCopyPostScriptName(font.boldFont) as String
            if regPS != boldPS {
                XCTAssertGreaterThanOrEqual(
                    ctWeightTrait(of: font.boldFont),
                    ctWeightTrait(of: font.regularFont),
                    "Heaviest weight should not be lighter than lightest weight for \(family)"
                )
            }
        }
    }

    func testAvailableWeightsAndNearestWeightMapping() {
        XCTAssertEqual(MonospaceFonts.availableWeights(for: "Menlo"), [.regular, .bold])
        XCTAssertEqual(MonospaceFonts.availableWeights(for: ".SFNSMono"), CodeFontWeight.allCases)
        XCTAssertEqual(MonospaceFonts.availableWeights(for: "Monaco"), CodeFontWeight.allCases)

        XCTAssertEqual(MonospaceFonts.nearestWeight(.thin, in: [.regular, .bold]), .regular)
        XCTAssertEqual(MonospaceFonts.nearestWeight(.extraBold, in: [.regular, .bold]), .bold)
        XCTAssertEqual(MonospaceFonts.nearestWeight(.semiBold, in: [.light, .regular, .bold]), .bold)
    }

    func testLigaturesCTLineShapingAndCaretOffsets() {
        let sample = "if lid <= 0 && ok != nil && x == 1"
        let familiesToTest: [String?] = [nil, "Menlo"] + (MonospaceFonts.installed().contains("Maple Mono") ? ["Maple Mono"] : [])

        for family in familiesToTest {
            for ligatures in [true, false] {
                let codeFont = CodeFont(size: 13, family: family, mainWeight: .regular, boldWeight: .bold, ligatures: ligatures)
                let attr = NSAttributedString(string: sample, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): codeFont.regularFont,
                    .ligature: ligatures ? 1 : 0,
                ])
                let line = CTLineCreateWithAttributedString(attr)
                let width = CTLineGetTypographicBounds(line, nil, nil, nil)
                XCTAssertGreaterThan(width, 0)

                let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
                XCTAssertFalse(runs.isEmpty)

                // Verify cursor offsets are monotonically non-decreasing across every UTF-16 index including `<=`, `!=`, `==`.
                var previousOffset: CGFloat = -1
                for idx in 0...attr.length {
                    let offset = CTLineGetOffsetForStringIndex(line, idx, nil)
                    XCTAssertGreaterThanOrEqual(offset, previousOffset)
                    previousOffset = offset
                }

                // Verify hit-testing round-trips inside a ligature operator (`<=` starts at index 7).
                let opOffset = CTLineGetOffsetForStringIndex(line, 7, nil)
                let hitIndex = CTLineGetStringIndexForPosition(line, CGPoint(x: opOffset + 0.5, y: 0))
                XCTAssertTrue((7...8).contains(hitIndex))
            }
        }

        // On ligature-capable coding fonts installed on this Mac (Maple Mono / FiraCode), verify glyph IDs actually toggle.
        let ligatureFamily = ["Maple Mono", "FiraCode Nerd Font"].first { MonospaceFonts.installed().contains($0) }
        if let ligatureFamily {
            let opSample = "<= != =="
            let onFont = CodeFont(size: 13, family: ligatureFamily, mainWeight: .regular, boldWeight: .bold, ligatures: true)
            let offFont = CodeFont(size: 13, family: ligatureFamily, mainWeight: .regular, boldWeight: .bold, ligatures: false)
            XCTAssertNotEqual(
                glyphIDs(for: opSample, font: onFont.regularFont, ligatureAttr: 1),
                glyphIDs(for: opSample, font: offFont.regularFont, ligatureAttr: 0),
                "Ligatures toggle should change CoreText shaped glyph IDs for \(ligatureFamily)"
            )
        }
    }

    private func ctWeightTrait(of font: CTFont) -> Double {
        let traits = CTFontCopyTraits(font) as? [CFString: Any]
        return (traits?[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0
    }

    private func glyphIDs(for text: String, font: CTFont, ligatureAttr: Int) -> [CGGlyph] {
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            .ligature: ligatureAttr,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        var glyphs: [CGGlyph] = []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            var buffer = [CGGlyph](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRangeMake(0, count), &buffer)
            glyphs.append(contentsOf: buffer)
        }
        return glyphs
    }

    func testSystemFontsDiscoveryAndResolution() {
        let all = SystemFonts.installed()
        XCTAssertTrue(all.contains("Helvetica"))
        XCTAssertTrue(all.contains("Georgia"))
        XCTAssertTrue(all.contains("Menlo"))
        XCTAssertFalse(all.contains { $0.hasPrefix(".") })
        XCTAssertEqual(all, all.sorted { $0.localizedStandardCompare($1) == .orderedAscending })

        let lightFace = SystemFonts.resolveCTFont(family: "PingFang SC", size: 14, weight: .light, italic: false)
        let boldFace = SystemFonts.resolveCTFont(family: "PingFang SC", size: 14, weight: .semiBold, italic: false)
        XCTAssertGreaterThan(ctWeightTrait(of: boldFace), ctWeightTrait(of: lightFace))

        // Fonts without a native italic face (e.g. PingFang SC) synthesize an oblique transform matrix.
        let obliqueFace = SystemFonts.resolveCTFont(family: "PingFang SC", size: 14, weight: .regular, italic: true)
        XCTAssertGreaterThan(CTFontGetMatrix(obliqueFace).c, 0.1)

        // Missing custom family gracefully falls back to system font.
        let fallback = SystemFonts.resolveCTFont(family: missing, size: 14, weight: .medium, italic: false)
        XCTAssertEqual(CTFontGetSize(fallback), 14)
    }

    func testEffectiveUIWeightPreservesBoldHierarchy() {
        XCTAssertEqual(CodeFontWeight.effectiveWeight(requested: .regular, base: .regular), .regular)
        XCTAssertEqual(CodeFontWeight.effectiveWeight(requested: .bold, base: .regular), .bold)

        // When base is light, regular text becomes light while bold project names stay at least bold.
        XCTAssertEqual(CodeFontWeight.effectiveWeight(requested: .regular, base: .light), .light)
        XCTAssertEqual(CodeFontWeight.effectiveWeight(requested: .medium, base: .light), .regular)
        XCTAssertEqual(CodeFontWeight.effectiveWeight(requested: .bold, base: .light), .bold)

        // When base is medium, bold accents step up further to stay visually distinct.
        XCTAssertEqual(CodeFontWeight.effectiveWeight(requested: .regular, base: .medium), .medium)
        XCTAssertEqual(CodeFontWeight.effectiveWeight(requested: .bold, base: .medium), .extraBold)
    }

    @MainActor
    func testSettingsUIAndMarkdownTypographyPersistence() {
        let suiteName = "FontTests.UIAndMarkdown.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = Settings(defaults: defaults)
        XCTAssertNil(fresh.uiFontFamily)
        XCTAssertEqual(fresh.uiFontWeight, .regular)
        XCTAssertNil(fresh.markdownFontFamily)
        XCTAssertNil(fresh.markdownHeadingFontFamily)
        XCTAssertEqual(fresh.markdownFontSize, 13)
        XCTAssertEqual(fresh.markdownFontWeight, .regular)
        XCTAssertEqual(fresh.markdownBoldFontWeight, .bold)

        fresh.uiFontFamily = "PingFang SC"
        fresh.uiFontSize = 15
        fresh.uiFontWeight = .light
        fresh.markdownFontFamily = "Georgia"
        fresh.markdownHeadingFontFamily = "Helvetica Neue"
        fresh.markdownFontSize = 16
        fresh.markdownFontWeight = .light
        fresh.markdownBoldFontWeight = .extraBold
        fresh.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.uiFontFamily, "PingFang SC")
        XCTAssertEqual(reloaded.uiFontSize, 15)
        XCTAssertEqual(reloaded.uiFontWeight, .light)
        XCTAssertEqual(reloaded.markdownFontFamily, "Georgia")
        XCTAssertEqual(reloaded.markdownHeadingFontFamily, "Helvetica Neue")
        XCTAssertEqual(reloaded.markdownFontSize, 16)
        XCTAssertEqual(reloaded.markdownFontWeight, .light)
        XCTAssertEqual(reloaded.markdownBoldFontWeight, .extraBold)

        let style = MarkdownTypographyStyle.current(fontSizeOverride: nil, settings: reloaded)
        XCTAssertEqual(style.bodyFontFamily, "Georgia")
        XCTAssertEqual(style.headingFontFamily, "Helvetica Neue")
        XCTAssertEqual(style.baseFontSize, 16)
        XCTAssertEqual(style.bodyWeight, .light)
        XCTAssertEqual(style.boldWeight, .extraBold)
        XCTAssertFalse(style.scaleWithUI)
    }

    @MainActor
    func testSearchableFontPickerFilteringAndMissingRetention() {
        let fonts = ["Georgia", "JetBrains Mono", "Menlo", "PingFang SC", "SF Pro"]

        let empty = SearchableFontPicker.filteredEntries(
            query: "",
            availableList: fonts,
            selection: "Menlo",
            defaultTitle: "System Default"
        )
        XCTAssertNil(empty.missingFamily)
        XCTAssertEqual(empty.entries.first?.family, nil)
        XCTAssertEqual(empty.entries.count, fonts.count + 1)

        let multiTerm = SearchableFontPicker.filteredEntries(
            query: "ping sc",
            availableList: fonts,
            selection: nil,
            defaultTitle: "System Default"
        )
        XCTAssertEqual(multiTerm.entries.map(\.family), ["PingFang SC"])

        let missingRes = SearchableFontPicker.filteredEntries(
            query: "No Such",
            availableList: fonts,
            selection: missing,
            defaultTitle: "System Default"
        )
        XCTAssertEqual(missingRes.missingFamily, missing)
        XCTAssertEqual(missingRes.entries.count, 1)
        XCTAssertEqual(missingRes.entries.first?.family, missing)
        XCTAssertEqual(missingRes.entries.first?.isMissing, true)
    }

    @MainActor
    func testMarkdownPerBlockSlotsAndLineSpacingPersistence() {
        let suiteName = "FontTests.MarkdownSlots.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = Settings(defaults: defaults)
        XCTAssertEqual(fresh.markdownLineSpacing, 3)
        XCTAssertEqual(fresh.markdownCodeLineSpacing, 2)
        XCTAssertEqual(fresh.markdownFauxBoldStrength, 5.5)
        XCTAssertTrue(fresh.markdownFontOverrides.isEmpty)

        fresh.markdownLineSpacing = 6.5
        fresh.markdownCodeLineSpacing = 4.5
        fresh.markdownFauxBoldStrength = 8.0
        fresh.setMarkdownFontFamily("Georgia", for: .h1)
        fresh.setMarkdownFontFamily("PingFang SC", for: .listLevel1)
        fresh.setMarkdownFontFamily("Menlo", for: .tableHeader)
        fresh.setMarkdownFontFamily("Charter", for: .mermaid)
        fresh.setMarkdownSlotStyle(
            MarkdownSlotStyle(fontFamily: "Georgia", fontSize: 22.5, fontWeight: .semiBold, emphasis: .boldItalic),
            for: .blockquote
        )
        fresh.setMarkdownSlotStyle(
            MarkdownSlotStyle(fontFamily: "Songti SC", fontSize: 15.0, fontWeight: .medium, emphasis: .italic),
            for: .body
        )
        fresh.setMarkdownSlotStyle(
            MarkdownSlotStyle(fontFamily: "Kaiti SC", fontSize: 20.0, fontWeight: .bold, emphasis: .boldItalic),
            for: .headingDefault
        )
        fresh.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.markdownLineSpacing, 6.5)
        XCTAssertEqual(reloaded.markdownCodeLineSpacing, 4.5)
        XCTAssertEqual(reloaded.markdownFauxBoldStrength, 8.0)
        XCTAssertEqual(reloaded.markdownFontFamily, "Songti SC")
        XCTAssertEqual(reloaded.markdownHeadingFontFamily, "Kaiti SC")
        let bodyReloaded = reloaded.markdownSlotStyle(for: .body)
        XCTAssertEqual(bodyReloaded.fontFamily, "Songti SC")
        XCTAssertEqual(bodyReloaded.fontSize, 15.0)
        XCTAssertEqual(bodyReloaded.emphasis, .italic)
        let headingDefaultReloaded = reloaded.markdownSlotStyle(for: .headingDefault)
        XCTAssertEqual(headingDefaultReloaded.fontFamily, "Kaiti SC")
        XCTAssertEqual(headingDefaultReloaded.fontSize, 20.0)
        XCTAssertEqual(headingDefaultReloaded.emphasis, .boldItalic)
        XCTAssertEqual(reloaded.markdownFontFamily(for: .h1), "Georgia")
        XCTAssertEqual(reloaded.markdownFontFamily(for: .listLevel1), "PingFang SC")
        XCTAssertEqual(reloaded.markdownFontFamily(for: .tableHeader), "Menlo")
        XCTAssertEqual(reloaded.markdownFontFamily(for: .mermaid), "Charter")
        let quoteStyle = reloaded.markdownSlotStyle(for: .blockquote)
        XCTAssertEqual(quoteStyle.fontFamily, "Georgia")
        XCTAssertEqual(quoteStyle.fontSize, 22.5)
        XCTAssertEqual(quoteStyle.fontWeight, .semiBold)
        XCTAssertEqual(quoteStyle.emphasis, .boldItalic)

        reloaded.resetAllMarkdownFontOverrides()
        XCTAssertTrue(reloaded.markdownFontOverrides.isEmpty)
        XCTAssertTrue(reloaded.markdownSlotStyles.isEmpty)
        XCTAssertEqual(reloaded.markdownLineSpacing, 6.5)
    }

    func testSingleWeightFontBoldDetectionTriggersFauxBold() {
        // Monaco only installs a Regular face on macOS, so bold differentiation should return false and enable software faux bold.
        XCTAssertFalse(
            SystemFonts.canRenderBoldDifference(
                family: "Monaco",
                baseWeight: .regular,
                boldWeight: .bold,
                design: .monospaced
            )
        )
        // Georgia has a dedicated Bold member, so bold differentiation returns true.
        XCTAssertTrue(
            SystemFonts.canRenderBoldDifference(
                family: "Georgia",
                baseWeight: .regular,
                boldWeight: .bold
            )
        )
    }

    @MainActor
    func testMarkdownTextBrightnessPersistenceAndPresets() {
        let suiteName = "FontTests.MarkdownTextBrightness.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = Settings(defaults: defaults)
        XCTAssertEqual(fresh.markdownBodyBrightness, Settings.defaultMarkdownBodyBrightness)
        XCTAssertEqual(fresh.markdownHeadingBrightness, Settings.defaultMarkdownHeadingBrightness)
        XCTAssertEqual(fresh.markdownBoldBrightness, Settings.defaultMarkdownBoldBrightness)
        XCTAssertEqual(fresh.markdownEmphasisBrightness, Settings.defaultMarkdownEmphasisBrightness)
        XCTAssertEqual(fresh.activeMarkdownBrightnessPreset, .balanced)
        XCTAssertFalse(fresh.hasCustomMarkdownTextBrightness)

        // Values are clamped to 40...100 and persisted cleanly.
        fresh.setMarkdownBrightness(25, for: .body)
        fresh.setMarkdownBrightness(92, for: .heading)
        fresh.setMarkdownBrightness(120, for: .bold)
        fresh.setMarkdownBrightness(70, for: .emphasis)

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.markdownBodyBrightness, 40)
        XCTAssertEqual(reloaded.markdownHeadingBrightness, 92)
        XCTAssertEqual(reloaded.markdownBoldBrightness, 100)
        XCTAssertEqual(reloaded.markdownEmphasisBrightness, 70)
        XCTAssertNil(reloaded.activeMarkdownBrightnessPreset)
        XCTAssertTrue(reloaded.hasCustomMarkdownTextBrightness)

        let style = MarkdownTypographyStyle.current(fontSizeOverride: nil, settings: reloaded)
        XCTAssertEqual(style.bodyBrightness, 40)
        XCTAssertEqual(style.headingBrightness, 92)
        XCTAssertEqual(style.boldBrightness, 100)
        XCTAssertEqual(style.emphasisBrightness, 70)

        reloaded.applyMarkdownBrightnessPreset(.soft)
        XCTAssertEqual(reloaded.activeMarkdownBrightnessPreset, .soft)
        XCTAssertEqual(reloaded.markdownBodyBrightness, 68)
        XCTAssertEqual(reloaded.markdownHeadingBrightness, 80)

        reloaded.resetMarkdownTextBrightness(for: .body)
        XCTAssertEqual(reloaded.markdownBodyBrightness, Settings.defaultMarkdownBodyBrightness)
        XCTAssertEqual(reloaded.markdownHeadingBrightness, 80)

        reloaded.resetMarkdownTextBrightness()
        XCTAssertEqual(reloaded.activeMarkdownBrightnessPreset, .balanced)
        XCTAssertFalse(reloaded.hasCustomMarkdownTextBrightness)
    }

    @MainActor
    func testIncrementalMainActorFontDiscoveryMatchesSyncLists() async {
        let incremental = await SystemFonts.loadInstalledFontFamiliesIncrementally(batchSize: 16)
        XCTAssertEqual(incremental.all, SystemFonts.installed())
        XCTAssertEqual(incremental.monospace, MonospaceFonts.installed())
        XCTAssertFalse(incremental.all.contains { $0.hasPrefix(".") })
        XCTAssertFalse(incremental.monospace.contains { $0.hasPrefix(".") })
        XCTAssertTrue(incremental.monospace.contains("Menlo"))
    }

    @MainActor
    func testInstalledFontFamilyListsCacheHitsAndClearsOnReset() async {
        SystemFonts.clearCaches()
        XCTAssertNil(SystemFonts.cachedInstalledFontFamilyListsIfPresent())
        let first = await SystemFonts.loadInstalledFontFamiliesIncrementally()
        XCTAssertNotNil(SystemFonts.cachedInstalledFontFamilyListsIfPresent())
        let second = await SystemFonts.loadInstalledFontFamiliesIncrementally()
        XCTAssertEqual(first.all, second.all)
        XCTAssertEqual(first.monospace, second.monospace)
        SystemFonts.clearCaches()
        XCTAssertNil(SystemFonts.cachedInstalledFontFamilyListsIfPresent())
    }

    @MainActor
    func testTerminalFontWeightPersistence() {
        let suiteName = "FontTests.TerminalWeight.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = Settings(defaults: defaults)
        XCTAssertEqual(fresh.terminalFontWeight, .regular)
        fresh.save()

        fresh.terminalFontWeight = .medium
        fresh.save()
        XCTAssertEqual(fresh.lastSaveWrittenKeys, ["terminalFontWeight"])

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.terminalFontWeight, .medium)
    }

    @MainActor
    func testTerminalFontWeightResolutionAndApply() {
        let menloRegular = MonospaceFonts.font(family: "Menlo", size: 13, weight: .regular)
        let menloBold = MonospaceFonts.font(family: "Menlo", size: 13, weight: .bold)
        XCTAssertEqual(menloRegular.fontName, "Menlo-Regular")
        XCTAssertEqual(menloBold.fontName, "Menlo-Bold")
        XCTAssertEqual(menloBold.pointSize, 13)
        XCTAssertGreaterThan(ctWeightTrait(of: menloBold as CTFont), ctWeightTrait(of: menloRegular as CTFont))

        let sysLight = MonospaceFonts.font(family: ".SFNSMono", size: 13, weight: .light)
        let sysBold = MonospaceFonts.font(family: ".SFNSMono", size: 13, weight: .bold)
        XCTAssertGreaterThan(ctWeightTrait(of: sysBold as CTFont), ctWeightTrait(of: sysLight as CTFont))

        let defaultLight = MonospaceFonts.font(family: nil, size: 13, weight: .light)
        let defaultBold = MonospaceFonts.font(family: nil, size: 13, weight: .bold)
        let defaultBoldCached = MonospaceFonts.font(family: nil, size: 13, weight: .bold)
        XCTAssertGreaterThan(ctWeightTrait(of: defaultBold as CTFont), ctWeightTrait(of: defaultLight as CTFont))
        XCTAssertTrue(defaultBold === defaultBoldCached)

        let boldInitSession = TerminalSession(
            projectID: UUID(),
            directory: URL(fileURLWithPath: NSTemporaryDirectory()),
            fontSize: 13,
            fontFamily: "Menlo",
            fontWeight: .bold
        )
        XCTAssertEqual(boldInitSession.view.font.fontName, "Menlo-Bold")

        let manager = TerminalManager()
        manager.sessions = [boldInitSession]
        manager.applyFont(size: 14, family: "Menlo", weight: .regular)
        XCTAssertEqual(boldInitSession.view.font.fontName, "Menlo-Regular")
        XCTAssertEqual(boldInitSession.view.font.pointSize, 14)
    }
}
