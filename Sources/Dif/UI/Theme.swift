import AppKit
import SwiftUI

/// The name people see: menus, window title, About, messages. The code and the `dif` command keep the old
/// short name. The bundle identifier is `com.nanshanbei.DiffCode`; builds before 2026-11-13 were
/// `app.dif.viewer`, whose settings `LegacyDefaults` copies over once.
let appName = "DiffCode"

// MARK: - Localisation

enum Localization {
    static let isChinese: Bool = Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
}

/// Picks the English or Chinese string to match the system language.
func L(_ en: String, _ zh: String) -> String { Localization.isChinese ? zh : en }

// MARK: - Colours

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    static func dyn(_ light: UInt32, _ dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        dynamic(light: NSColor(hex: light, alpha: lightAlpha), dark: NSColor(hex: dark, alpha: darkAlpha))
    }

    static func parseHexColor(_ raw: String) -> UInt32? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        return value
    }

    static func normalizedHexColor(_ raw: String?) -> String? {
        guard let raw, let value = parseHexColor(raw) else { return nil }
        return String(format: "#%06X", value)
    }

    static func fromHex(_ hex: String) -> NSColor? {
        guard let value = parseHexColor(hex) else { return nil }
        return NSColor(hex: value)
    }

    var hexString: String? {
        guard let srgb = usingColorSpace(.sRGB) else { return nil }
        let r = Int((min(1, max(0, srgb.redComponent)) * 255).rounded())
        let g = Int((min(1, max(0, srgb.greenComponent)) * 255).rounded())
        let b = Int((min(1, max(0, srgb.blueComponent)) * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

/// Chrome colours, resolved automatically for light and dark appearance.
enum Palette {
    static let window = NSColor.dyn(0xFFFFFF, 0x1E1F22)
    static let sidebar = NSColor.dyn(0xF0F1F4, 0x232428)
    static let panel = NSColor.dyn(0xF7F8FA, 0x2B2D30)
    static let elevated = NSColor.dyn(0xFFFFFF, 0x2F3136)
    static let border = NSColor.dyn(0xE1E3E8, 0x14151A)
    static let hairline = NSColor.dyn(0xEBECF0, 0x393B40)
    static let islandFrame = NSColor.dyn(0xE8EBF0, 0x31353A)
    static let islandBorder = NSColor.dyn(0x000000, 0xFFFFFF, lightAlpha: 0.09, darkAlpha: 0.08)
    static let textPrimary = NSColor.dyn(0x1F2329, 0xDFE1E5)
    static let textSecondary = NSColor.dyn(0x6C707E, 0x9DA0A8)
    static let textTertiary = NSColor.dyn(0xA2A6B3, 0x868A91)
    static let accent = NSColor.dyn(0x3574F0, 0x548AF7)
    static let hover = NSColor.dyn(0x000000, 0xFFFFFF, lightAlpha: 0.05, darkAlpha: 0.06)
    static let selection = NSColor.dyn(0x3574F0, 0x548AF7, lightAlpha: 0.16, darkAlpha: 0.28)
    static let chip = NSColor.dyn(0x000000, 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.09)
    static let added = NSColor.dyn(0x1E8A34, 0x73BD79)
    static let removed = NSColor.dyn(0xC7392F, 0xE5736B)
    // SemanticDiff: moved code (distinct violet-indigo), fold bar, and 6 coordinated rename accents.
    static let movedBg = NSColor.dyn(0x7C4DFF, 0x9B72FF, lightAlpha: 0.13, darkAlpha: 0.20)
    static let movedBorder = NSColor.dyn(0x6D4AFF, 0xA882FF, lightAlpha: 0.55, darkAlpha: 0.65)
    static let movedAccent = NSColor.dyn(0x6338F0, 0xB392FF)
    static let foldBg = NSColor.dyn(0xF2F4F8, 0x262930)
    static let foldHoverBg = NSColor.dyn(0xE6EBF5, 0x303540)
    static let foldText = NSColor.dyn(0x5E6677, 0x9AA2B2)
    static let renameAccents: [NSColor] = [
        NSColor.dyn(0x0D9488, 0x2DD4BF), // teal
        NSColor.dyn(0x7C3AED, 0xA78BFA), // violet
        NSColor.dyn(0xD97706, 0xFBBF24), // amber
        NSColor.dyn(0xDB2777, 0xF472B6), // rose
        NSColor.dyn(0x2563EB, 0x60A5FA), // indigo
        NSColor.dyn(0x059669, 0x34D399), // emerald
    ]

    static func renameAccent(at index: Int) -> NSColor {
        let count = renameAccents.count
        return renameAccents[((index % count) + count) % count]
    }

    static func status(_ kind: FileChange.Kind?) -> NSColor {
        switch kind {
        case .modified: return NSColor.dyn(0x1F5FD0, 0x6CA6F5)
        case .added: return added
        case .deleted: return NSColor.dyn(0x7A7E87, 0x8C9199)
        case .renamed: return NSColor.dyn(0x17858A, 0x4EC9B0)
        case .untracked: return NSColor.dyn(0xB3402E, 0xE0766B)
        case .conflicted: return NSColor.dyn(0xD12F2F, 0xF26C6C)
        case nil: return textPrimary
        }
    }
}

extension Color {
    init(_ ns: NSColor) { self.init(nsColor: ns) }
    static let difWindow = Color(Palette.window)
    static let difSidebar = Color(Palette.sidebar)
    static let difPanel = Color(Palette.panel)
    static let difElevated = Color(Palette.elevated)
    static let difBorder = Color(Palette.border)
    static let difHairline = Color(Palette.hairline)
    static let difIslandFrame = Color(Palette.islandFrame)
    static let difIslandBorder = Color(Palette.islandBorder)
    static let difText = Color(Palette.textPrimary)
    static let difText2 = Color(Palette.textSecondary)
    static let difText3 = Color(Palette.textTertiary)
    static let difAccent = Color(Palette.accent)
    static let difHover = Color(Palette.hover)
    static let difSelection = Color(Palette.selection)
    static let difChip = Color(Palette.chip)
    static let difAdded = Color(Palette.added)
    static let difRemoved = Color(Palette.removed)
    static let difMovedBg = Color(Palette.movedBg)
    static let difMovedBorder = Color(Palette.movedBorder)
    static let difMovedAccent = Color(Palette.movedAccent)
    static let difFoldBg = Color(Palette.foldBg)
    static let difFoldHoverBg = Color(Palette.foldHoverBg)
    static let difFoldText = Color(Palette.foldText)
    static func difRenameAccent(at index: Int) -> Color { Color(Palette.renameAccent(at: index)) }
    static func status(_ kind: FileChange.Kind?) -> Color { Color(Palette.status(kind)) }
}

/// Fill, border, and accent colours for one cross-hunk `RenameGroup` palette slot.
struct RenameHighlightStyle: Equatable, Sendable {
    let fill: CGColor
    let border: CGColor
    let accent: CGColor
}

// MARK: - Code canvas theme

/// Foreground colour and font traits for one `TokenKind`.
struct TokenStyle: Equatable, Sendable {
    let color: CGColor
    let bold: Bool
    let italic: Bool

    init(_ color: CGColor, bold: Bool = false, italic: Bool = false) {
        self.color = color
        self.bold = bold
        self.italic = italic
    }
}

/// Pre-resolved CGColors and token styles for the code canvas, so drawing never touches dynamic colour lookup.
struct CanvasTheme {
    let isDark: Bool
    let background: CGColor
    let text: CGColor
    let gutterText: CGColor
    let gutterTextStrong: CGColor
    /// Default token styles indexed by `TokenKind.rawValue` (0...25).
    let syntax: [TokenStyle]
    /// GoLand-inspired palette for Go files, indexed by `TokenKind.rawValue` (0...25).
    let goSyntax: [TokenStyle]
    // Side-by-side follows the IntelliJ convention: blue = modified, green = inserted, grey = deleted.
    let modified: CGColor, modifiedWord: CGColor, modifiedMark: CGColor, modifiedBorder: CGColor
    let added: CGColor, addedWord: CGColor, addedMark: CGColor, addedBorder: CGColor
    let deleted: CGColor, deletedWord: CGColor, deletedMark: CGColor, deletedBorder: CGColor
    // Unified view uses the universal red/green.
    let removedLine: CGColor, removedWord: CGColor, removedBorder: CGColor
    // SemanticDiff: moved blocks (violet-indigo), cross-hunk rename groups (6 slots), and unchanged fold bars.
    let moved: CGColor, movedWord: CGColor, movedMark: CGColor, movedBorder: CGColor, movedAccent: CGColor
    let conflict: CGColor, conflictWord: CGColor, conflictMark: CGColor, conflictBorder: CGColor
    let resolvedChunk: CGColor, resolvedBorder: CGColor
    let renamePalette: [RenameHighlightStyle]
    let foldBg: CGColor, foldHoverBg: CGColor, foldBorder: CGColor, foldText: CGColor
    let selection: CGColor
    let searchMatch: CGColor
    let searchCurrent: CGColor
    let focusLine: CGColor
    let separator: CGColor
    let rulerThumb: CGColor
    let accent: CGColor
    let stickyBg: CGColor
    let stickyHoverBg: CGColor
    let stickyBorder: CGColor
    let stickyShadow: CGColor

    private static func c(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor { NSColor(hex: hex, alpha: alpha).cgColor }

    func styles(for language: LanguageSpec?) -> [TokenStyle] {
        language?.name == "Go" ? goSyntax : syntax
    }

    func style(for kind: TokenKind, language: LanguageSpec? = nil) -> TokenStyle {
        let table = styles(for: language)
        let idx = Int(kind.rawValue)
        return idx < table.count ? table[idx] : TokenStyle(text)
    }

    private static let darkSyntaxPalette: [TokenStyle] = [
        TokenStyle(c(0xBCBEC4)),                   // 0: plain
        TokenStyle(c(0xCF8E6D)),                   // 1: keyword (JetBrains New UI Dark)
        TokenStyle(c(0x6AAB73)),                   // 2: string
        TokenStyle(c(0x7A7E85), italic: true),     // 3: comment
        TokenStyle(c(0x2AACB8)),                   // 4: number
        TokenStyle(c(0xB3AE60)),                   // 5: annotation
        TokenStyle(c(0x56A8F5)),                   // 6: function
        TokenStyle(c(0xC77DBB), italic: true),     // 7: constant
        TokenStyle(c(0xD5B778)),                   // 8: tag
        TokenStyle(c(0xBABABA)),                   // 9: attribute
        TokenStyle(c(0x6FAFBD)),                   // 10: type
        TokenStyle(c(0x6FAFBD), italic: true),     // 11: interface
        TokenStyle(c(0x56A8F5)),                   // 12: method
        TokenStyle(c(0x8888C6)),                   // 13: builtin
        TokenStyle(c(0xAFBF7E)),                   // 14: namespace
        TokenStyle(c(0xC77DBB)),                   // 15: property
        TokenStyle(c(0xBCBEC4)),                   // 16: parameter
        TokenStyle(c(0xBCBEC4)),                   // 17: variable
        TokenStyle(c(0x16BAAC)),                   // 18: typeParameter
        TokenStyle(c(0xBCBEC4)),                   // 19: operator
        TokenStyle(c(0x56A8F5)),                   // 20: exportedFunction
        TokenStyle(c(0xC77DBB), italic: true),     // 21: exportedConstant
        TokenStyle(c(0xBCBEC4)),                   // 22: exportedVariable
        TokenStyle(c(0x8888C6)),                   // 23: builtinType
        TokenStyle(c(0x6FAFBD)),                   // 24: exportedType
        TokenStyle(c(0xC77DBB)),                   // 25: exportedProperty
    ]

    private static let darkGoLandPalette: [TokenStyle] = [
        TokenStyle(c(0xBCBEC4)),                   // 0: plain
        TokenStyle(c(0xB8525E), italic: true),     // 1: keyword (coral/crimson red italic: func, go, defer, for, range, if, return, map)
        TokenStyle(c(0x6AAB73)),                   // 2: string
        TokenStyle(c(0x7A7E85), italic: true),     // 3: comment
        TokenStyle(c(0xD9A589)),                   // 4: number (warm amber/peach)
        TokenStyle(c(0xB3AE60)),                   // 5: annotation / struct tag
        TokenStyle(c(0x4E8EC6), italic: true),     // 6: function (unexported func: soft blue italic)
        TokenStyle(c(0xC8569C), italic: true),     // 7: constant (unexported const & nil/true/false/iota: orchid purple italic)
        TokenStyle(c(0xD5B778)),                   // 8: tag
        TokenStyle(c(0xBABABA)),                   // 9: attribute
        TokenStyle(c(0x9E9978), italic: true),     // 10: type (unexported type/struct: olive-tan italic)
        TokenStyle(c(0x9E8DD4)),                   // 11: interface (soft lavender)
        TokenStyle(c(0x4E8EC6), italic: true),     // 12: method (unexported method: soft blue italic)
        TokenStyle(c(0x84A9E8), italic: true),     // 13: builtin (builtin func: periwinkle/sky blue italic: make, delete, len)
        TokenStyle(c(0x919758)),                   // 14: namespace (package identifier: olive/sage green)
        TokenStyle(c(0x8F9196), italic: true),     // 15: property (unexported struct field: muted gray italic)
        TokenStyle(c(0xB3B2B6), italic: true),     // 16: parameter (function param & method receiver: warm gray italic)
        TokenStyle(c(0xBCBEC4)),                   // 17: variable (local variable: neutral light gray)
        TokenStyle(c(0x50B8A8)),                   // 18: typeParameter (generic type param)
        TokenStyle(c(0xBCBEC4)),                   // 19: operator
        TokenStyle(c(0x2E8CE6), bold: true),       // 20: exportedFunction (exported func/method decl & call: vivid blue BOLD)
        TokenStyle(c(0xDCDDD7), bold: true),       // 21: exportedConstant (exported const decl & ref: bright off-white BOLD)
        TokenStyle(c(0x7C6EE0), bold: true),       // 22: exportedVariable (exported package var: indigo/purple BOLD)
        TokenStyle(c(0xE01F92), bold: true),       // 23: builtinType (int64, bool, string, error, any: vivid magenta BOLD)
        TokenStyle(c(0xDFC7B3)),                   // 24: exportedType (exported struct/type: warm sand regular)
        TokenStyle(c(0xC6C7CC)),                   // 25: exportedProperty (exported struct field: light gray regular)
    ]

    private static let lightSyntaxPalette: [TokenStyle] = [
        TokenStyle(c(0x1F2329)),                   // 0: plain
        TokenStyle(c(0x0033B3), bold: true),       // 1: keyword (classic IntelliJ Light bold blue)
        TokenStyle(c(0x067D17)),                   // 2: string
        TokenStyle(c(0x8C8C8C), italic: true),     // 3: comment
        TokenStyle(c(0x1750EB)),                   // 4: number
        TokenStyle(c(0x9E880D)),                   // 5: annotation
        TokenStyle(c(0x00627A)),                   // 6: function
        TokenStyle(c(0x871094), italic: true),     // 7: constant
        TokenStyle(c(0x0033B3)),                   // 8: tag
        TokenStyle(c(0x174AD4)),                   // 9: attribute
        TokenStyle(c(0x007E8A)),                   // 10: type
        TokenStyle(c(0x007E8A), italic: true),     // 11: interface
        TokenStyle(c(0x00627A)),                   // 12: method
        TokenStyle(c(0x0033B3)),                   // 13: builtin
        TokenStyle(c(0x20999D)),                   // 14: namespace
        TokenStyle(c(0x871094)),                   // 15: property
        TokenStyle(c(0x080808)),                   // 16: parameter
        TokenStyle(c(0x080808)),                   // 17: variable
        TokenStyle(c(0x007E8A)),                   // 18: typeParameter
        TokenStyle(c(0x080808)),                   // 19: operator
        TokenStyle(c(0x00627A)),                   // 20: exportedFunction
        TokenStyle(c(0x871094), italic: true),     // 21: exportedConstant
        TokenStyle(c(0x080808)),                   // 22: exportedVariable
        TokenStyle(c(0x0033B3)),                   // 23: builtinType
        TokenStyle(c(0x007E8A)),                   // 24: exportedType
        TokenStyle(c(0x871094)),                   // 25: exportedProperty
    ]

    private static let lightGoLandPalette: [TokenStyle] = [
        TokenStyle(c(0x1F2329)),                   // 0: plain (GoLand Light)
        TokenStyle(c(0xA8283B), italic: true),     // 1: keyword (crimson/coral italic)
        TokenStyle(c(0x067D17)),                   // 2: string
        TokenStyle(c(0x8C8C8C), italic: true),     // 3: comment
        TokenStyle(c(0xB5541C)),                   // 4: number (warm amber)
        TokenStyle(c(0x8A7308)),                   // 5: annotation / struct tag
        TokenStyle(c(0x246A9E), italic: true),     // 6: function (unexported func: soft blue italic)
        TokenStyle(c(0x9B2378), italic: true),     // 7: constant (unexported const & nil/true/false/iota: orchid italic)
        TokenStyle(c(0x0033B3)),                   // 8: tag
        TokenStyle(c(0x174AD4)),                   // 9: attribute
        TokenStyle(c(0x6B6538), italic: true),     // 10: type (unexported type: olive-tan italic)
        TokenStyle(c(0x684DB0)),                   // 11: interface (lavender-purple)
        TokenStyle(c(0x246A9E), italic: true),     // 12: method (unexported method: soft blue italic)
        TokenStyle(c(0x2E6DA4), italic: true),     // 13: builtin (builtin func: sky-blue italic)
        TokenStyle(c(0x566B2F)),                   // 14: namespace (package identifier: olive green)
        TokenStyle(c(0x6B707B), italic: true),     // 15: property (unexported struct field: muted gray italic)
        TokenStyle(c(0x4A4D57), italic: true),     // 16: parameter (function param & receiver: warm gray italic)
        TokenStyle(c(0x1F2329)),                   // 17: variable (local variable)
        TokenStyle(c(0x0E7C73)),                   // 18: typeParameter
        TokenStyle(c(0x1F2329)),                   // 19: operator
        TokenStyle(c(0x0A5EB8), bold: true),       // 20: exportedFunction (exported func/method decl & call: vivid blue BOLD)
        TokenStyle(c(0x181A1F), bold: true),       // 21: exportedConstant (exported const decl & ref: crisp dark BOLD)
        TokenStyle(c(0x5842C3), bold: true),       // 22: exportedVariable (exported package var: indigo/purple BOLD)
        TokenStyle(c(0xB81474), bold: true),       // 23: builtinType (int64, bool, string, error, any: vivid magenta BOLD)
        TokenStyle(c(0x8A5A2B)),                   // 24: exportedType (exported struct/type: warm bronze)
        TokenStyle(c(0x2C3038)),                   // 25: exportedProperty (exported struct field: dark neutral gray)
    ]

    private static let darkRenamePalette: [RenameHighlightStyle] = [
        RenameHighlightStyle(fill: c(0x2DD4BF, 0.18), border: c(0x2DD4BF, 0.72), accent: c(0x2DD4BF)),
        RenameHighlightStyle(fill: c(0xA78BFA, 0.19), border: c(0xA78BFA, 0.74), accent: c(0xA78BFA)),
        RenameHighlightStyle(fill: c(0xFBBF24, 0.18), border: c(0xFBBF24, 0.72), accent: c(0xFBBF24)),
        RenameHighlightStyle(fill: c(0xF472B6, 0.18), border: c(0xF472B6, 0.72), accent: c(0xF472B6)),
        RenameHighlightStyle(fill: c(0x60A5FA, 0.19), border: c(0x60A5FA, 0.74), accent: c(0x60A5FA)),
        RenameHighlightStyle(fill: c(0x34D399, 0.18), border: c(0x34D399, 0.72), accent: c(0x34D399)),
    ]

    private static let lightRenamePalette: [RenameHighlightStyle] = [
        RenameHighlightStyle(fill: c(0x0D9488, 0.13), border: c(0x0D9488, 0.62), accent: c(0x0D9488)),
        RenameHighlightStyle(fill: c(0x7C3AED, 0.12), border: c(0x7C3AED, 0.60), accent: c(0x7C3AED)),
        RenameHighlightStyle(fill: c(0xD97706, 0.14), border: c(0xD97706, 0.62), accent: c(0xD97706)),
        RenameHighlightStyle(fill: c(0xDB2777, 0.12), border: c(0xDB2777, 0.60), accent: c(0xDB2777)),
        RenameHighlightStyle(fill: c(0x2563EB, 0.12), border: c(0x2563EB, 0.60), accent: c(0x2563EB)),
        RenameHighlightStyle(fill: c(0x059669, 0.13), border: c(0x059669, 0.60), accent: c(0x059669)),
    ]

    static let dark = CanvasTheme(
        isDark: true,
        background: c(0x1E1F22),
        text: c(0xBCBEC4),
        gutterText: c(0x4E525A),
        gutterTextStrong: c(0xA1A5AD),
        syntax: darkSyntaxPalette,
        goSyntax: darkGoLandPalette,
        modified: c(0x3574F0, 0.20), modifiedWord: c(0x3574F0, 0.40), modifiedMark: c(0x5C92F7), modifiedBorder: c(0x5C92F7, 0.55),
        added: c(0x3FA65A, 0.20), addedWord: c(0x3FA65A, 0.42), addedMark: c(0x57B46F), addedBorder: c(0x57B46F, 0.55),
        deleted: c(0x868A93, 0.20), deletedWord: c(0x868A93, 0.40), deletedMark: c(0x8E929B), deletedBorder: c(0x8E929B, 0.52),
        removedLine: c(0xE5534B, 0.17), removedWord: c(0xE5534B, 0.38), removedBorder: c(0xE5534B, 0.55),
        moved: c(0x9B72FF, 0.19), movedWord: c(0x9B72FF, 0.42), movedMark: c(0xB392FF), movedBorder: c(0xA882FF, 0.65), movedAccent: c(0xB392FF),
        conflict: c(0xE5534B, 0.22), conflictWord: c(0xE5534B, 0.44), conflictMark: c(0xF26C6C), conflictBorder: c(0xF26C6C, 0.72),
        resolvedChunk: c(0x868A93, 0.08), resolvedBorder: c(0x868A93, 0.32),
        renamePalette: darkRenamePalette,
        foldBg: c(0x262930), foldHoverBg: c(0x303540), foldBorder: c(0x3E434D), foldText: c(0x9AA2B2),
        selection: c(0x2F65CA, 0.55),
        searchMatch: c(0xE8B339, 0.35),
        searchCurrent: c(0xF5A623, 0.85),
        focusLine: c(0xFFFFFF, 0.06),
        separator: c(0x393B40),
        rulerThumb: c(0xFFFFFF, 0.12),
        accent: c(0x548AF7),
        stickyBg: c(0x181B22, 0.95),
        stickyHoverBg: c(0x252933, 0.97),
        stickyBorder: c(0xFFFFFF, 0.18),
        stickyShadow: c(0x000000, 0.42)
    )

    static let light = CanvasTheme(
        isDark: false,
        background: c(0xFFFFFF),
        text: c(0x1F2329),
        gutterText: c(0xB4B8C2),
        gutterTextStrong: c(0x5A5E69),
        syntax: lightSyntaxPalette,
        goSyntax: lightGoLandPalette,
        modified: c(0x3574F0, 0.13), modifiedWord: c(0x3574F0, 0.28), modifiedMark: c(0x3574F0), modifiedBorder: c(0x3574F0, 0.48),
        added: c(0x2DA44E, 0.15), addedWord: c(0x2DA44E, 0.32), addedMark: c(0x2DA44E), addedBorder: c(0x2DA44E, 0.50),
        deleted: c(0x6E7481, 0.14), deletedWord: c(0x6E7481, 0.28), deletedMark: c(0x868B97), deletedBorder: c(0x6E7481, 0.46),
        removedLine: c(0xE5534B, 0.12), removedWord: c(0xE5534B, 0.28), removedBorder: c(0xE5534B, 0.48),
        moved: c(0x7C4DFF, 0.13), movedWord: c(0x7C4DFF, 0.30), movedMark: c(0x6D4AFF), movedBorder: c(0x6D4AFF, 0.55), movedAccent: c(0x6338F0),
        conflict: c(0xE5534B, 0.14), conflictWord: c(0xE5534B, 0.30), conflictMark: c(0xD12F2F), conflictBorder: c(0xD12F2F, 0.60),
        resolvedChunk: c(0x6E7481, 0.06), resolvedBorder: c(0x6E7481, 0.28),
        renamePalette: lightRenamePalette,
        foldBg: c(0xF2F4F8), foldHoverBg: c(0xE6EBF5), foldBorder: c(0xDCE1EB), foldText: c(0x5E6677),
        selection: c(0x3574F0, 0.28),
        searchMatch: c(0xF5C542, 0.45),
        searchCurrent: c(0xF59E0B, 0.90),
        focusLine: c(0x000000, 0.045),
        separator: c(0xEBECF0),
        rulerThumb: c(0x000000, 0.10),
        accent: c(0x3574F0),
        stickyBg: c(0xF7F9FC, 0.95),
        stickyHoverBg: c(0xEEF2F8, 0.97),
        stickyBorder: c(0x000000, 0.14),
        stickyShadow: c(0x000000, 0.14)
    )

    func line(_ kind: Hunk.Kind) -> CGColor {
        switch kind {
        case .modified: return modified
        case .added: return added
        case .deleted: return deleted
        }
    }

    func line(for hunk: Hunk) -> CGColor {
        hunk.moveInfo != nil ? moved : line(hunk.kind)
    }

    func word(_ kind: Hunk.Kind) -> CGColor {
        switch kind {
        case .modified: return modifiedWord
        case .added: return addedWord
        case .deleted: return deletedWord
        }
    }

    func word(for hunk: Hunk) -> CGColor {
        hunk.moveInfo != nil ? movedWord : word(hunk.kind)
    }

    func mark(_ kind: Hunk.Kind) -> CGColor {
        switch kind {
        case .modified: return modifiedMark
        case .added: return addedMark
        case .deleted: return deletedMark
        }
    }

    func mark(for hunk: Hunk) -> CGColor {
        hunk.moveInfo != nil ? movedMark : mark(hunk.kind)
    }

    func focusedBorder(_ kind: Hunk.Kind) -> CGColor {
        switch kind {
        case .modified: return modifiedBorder
        case .added: return addedBorder
        case .deleted: return deletedBorder
        }
    }

    func focusedBorder(for hunk: Hunk) -> CGColor {
        hunk.moveInfo != nil ? movedBorder : focusedBorder(hunk.kind)
    }

    func renameStyle(at colorIndex: Int) -> RenameHighlightStyle {
        let count = renamePalette.count
        return renamePalette[((colorIndex % count) + count) % count]
    }
}

/// Selectable font weights for code rendering (GoLand-style Main weight and Bold weight).
enum CodeFontWeight: String, CaseIterable, Codable, Identifiable, Sendable {
    case thin
    case extraLight
    case light
    case regular
    case medium
    case semiBold
    case bold
    case extraBold
    case black

    var id: String { rawValue }

    var title: String {
        switch self {
        case .thin: return "Thin"
        case .extraLight: return "ExtraLight"
        case .light: return "Light"
        case .regular: return "Regular"
        case .medium: return "Medium"
        case .semiBold: return "SemiBold"
        case .bold: return "Bold"
        case .extraBold: return "ExtraBold"
        case .black: return "Black"
        }
    }

    var cssWeight: CGFloat {
        switch self {
        case .thin: return 100
        case .extraLight: return 200
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        case .semiBold: return 600
        case .bold: return 700
        case .extraBold: return 800
        case .black: return 900
        }
    }

    var nsWeight: NSFont.Weight {
        switch self {
        case .thin: return .ultraLight
        case .extraLight: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semiBold: return .semibold
        case .bold: return .bold
        case .extraBold: return .heavy
        case .black: return .black
        }
    }

    /// CoreText `kCTFontWeightTrait` scale (`-1.0 ... 1.0`).
    var ctWeightTrait: CGFloat {
        switch self {
        case .thin: return -0.80
        case .extraLight: return -0.60
        case .light: return -0.40
        case .regular: return 0.00
        case .medium: return 0.23
        case .semiBold: return 0.30
        case .bold: return 0.40
        case .extraBold: return 0.56
        case .black: return 0.62
        }
    }

    /// AppKit `NSFontManager` weight scale (`2, 3, 4, 5, 6, 8, 9, 10, 11`).
    var appKitWeight: Int {
        switch self {
        case .thin: return 2
        case .extraLight: return 3
        case .light: return 4
        case .regular: return 5
        case .medium: return 6
        case .semiBold: return 8
        case .bold: return 9
        case .extraBold: return 10
        case .black: return 11
        }
    }

    var swiftUIWeight: Font.Weight {
        switch self {
        case .thin: return .ultraLight
        case .extraLight: return .thin
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semiBold: return .semibold
        case .bold: return .bold
        case .extraBold: return .heavy
        case .black: return .black
        }
    }

    /// Ordered rank from lightest (`0`) to heaviest (`8`).
    var rank: Int {
        switch self {
        case .thin: return 0
        case .extraLight: return 1
        case .light: return 2
        case .regular: return 3
        case .medium: return 4
        case .semiBold: return 5
        case .bold: return 6
        case .extraBold: return 7
        case .black: return 8
        }
    }

    var localizedLabel: String {
        switch self {
        case .thin: return L("Thin", "Thin (极细)")
        case .extraLight: return L("ExtraLight", "ExtraLight (特细)")
        case .light: return L("Light", "Light (细体)")
        case .regular: return L("Regular", "Regular (常规)")
        case .medium: return L("Medium", "Medium (中等)")
        case .semiBold: return L("SemiBold", "SemiBold (半粗)")
        case .bold: return L("Bold", "Bold (粗体)")
        case .extraBold: return L("ExtraBold", "ExtraBold (特粗)")
        case .black: return L("Black", "Black (黑体)")
        }
    }

    static func from(_ weight: Font.Weight) -> CodeFontWeight {
        switch weight {
        case .ultraLight: return .thin
        case .thin: return .extraLight
        case .light: return .light
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semiBold
        case .bold: return .bold
        case .heavy: return .extraBold
        case .black: return .black
        default: return .regular
        }
    }

    /// Shifts `requested` relative to a user-chosen `base` weight while preserving bold emphasis for headings and project names.
    static func effectiveWeight(requested: Font.Weight, base: CodeFontWeight) -> CodeFontWeight {
        let req = from(requested)
        if req == .regular { return base }
        let delta = req.rank - CodeFontWeight.regular.rank
        let shifted = min(allCases.count - 1, max(0, base.rank + delta))
        let resultRank = req.rank >= CodeFontWeight.bold.rank ? max(req.rank, shifted) : shifted
        return allCases[resultRank]
    }
}

/// Thread-safe in-memory cache for expensive AppKit/CoreText font discovery, weight inspection,
/// variation axis lookup, ligature application, and SwiftUI `Font` construction.
/// Automatically invalidated when system font registrations change.
private final class FontResolutionCache: @unchecked Sendable {
    static let shared = FontResolutionCache()

    struct CTFontKey: Hashable {
        let family: String?
        let sizeCentis: Int
        let weight: CodeFontWeight
        let italic: Bool
        let designRaw: Int
    }

    struct BoldDiffKey: Hashable {
        let family: String?
        let baseWeight: CodeFontWeight
        let boldWeight: CodeFontWeight
        let italic: Bool
        let designRaw: Int
    }

    struct CodeCTFontKey: Hashable {
        let family: String?
        let sizeCentis: Int
        let weight: CodeFontWeight
        let italic: Bool
        let ligatures: Bool
    }

    struct CodeFontStructKey: Hashable {
        let family: String?
        let sizeCentis: Int
        let mainWeight: CodeFontWeight
        let boldWeight: CodeFontWeight
        let ligatures: Bool
    }

    private let lock = NSLock()
    private var resolvedFamily: [String: String?] = [:]
    private var regularPostScriptName: [String: String?] = [:]
    private var hasJetBrainsMonoRegular: Bool?
    private var defaultMonospaceFamily: String??
    private var familyMembers: [String: [SystemFonts.FamilyMember]] = [:]
    private var variationWeightRange: [String: ClosedRange<CGFloat>?] = [:]
    private var availableWeights: [String: [CodeFontWeight]] = [:]
    private var installedFontFamilies: (all: [String], monospace: [String])?
    private var ctFonts: [CTFontKey: CTFont] = [:]
    private var swiftUIFonts: [CTFontKey: Font] = [:]
    private var boldDifferences: [BoldDiffKey: Bool] = [:]
    private var codeCTFonts: [CodeCTFontKey: CTFont] = [:]
    private var codeFontStructs: [CodeFontStructKey: CodeFont] = [:]
    private var observer: NSObjectProtocol?

    private let maxFontEntries = 2048
    private let maxCodeFontEntries = 1024
    private let maxCodeStructEntries = 128

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: kCTFontManagerRegisteredFontsChangedNotification as Notification.Name,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearAll()
        }
    }

    func clearAll() {
        lock.lock()
        resolvedFamily.removeAll()
        regularPostScriptName.removeAll()
        hasJetBrainsMonoRegular = nil
        defaultMonospaceFamily = nil
        familyMembers.removeAll()
        variationWeightRange.removeAll()
        availableWeights.removeAll()
        installedFontFamilies = nil
        ctFonts.removeAll()
        swiftUIFonts.removeAll()
        boldDifferences.removeAll()
        codeCTFonts.removeAll()
        codeFontStructs.removeAll()
        lock.unlock()
    }

    static func designRaw(_ design: Font.Design) -> Int {
        switch design {
        case .default: 0
        case .serif: 1
        case .rounded: 2
        case .monospaced: 3
        @unknown default: 0
        }
    }

    static func sizeCentis(_ size: CGFloat) -> Int {
        Int((size * 100).rounded())
    }

    func cachedResolvedFamily(for family: String, compute: () -> String?) -> String? {
        lock.lock()
        if let hit = resolvedFamily[family] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        resolvedFamily[family] = computed
        lock.unlock()
        return computed
    }

    func cachedRegularPostScriptName(for family: String, compute: () -> String?) -> String? {
        lock.lock()
        if let hit = regularPostScriptName[family] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        regularPostScriptName[family] = computed
        lock.unlock()
        return computed
    }

    func cachedHasJetBrainsMonoRegular(compute: () -> Bool) -> Bool {
        lock.lock()
        if let hit = hasJetBrainsMonoRegular {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        hasJetBrainsMonoRegular = computed
        lock.unlock()
        return computed
    }

    func cachedDefaultMonospaceFamily(compute: () -> String?) -> String? {
        lock.lock()
        if let hit = defaultMonospaceFamily {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        defaultMonospaceFamily = .some(computed)
        lock.unlock()
        return computed
    }

    func cachedFamilyMembers(of family: String, compute: () -> [SystemFonts.FamilyMember]) -> [SystemFonts.FamilyMember] {
        lock.lock()
        if let hit = familyMembers[family] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        familyMembers[family] = computed
        lock.unlock()
        return computed
    }

    func cachedVariationWeightRange(forPostScriptName psName: String, compute: () -> ClosedRange<CGFloat>?) -> ClosedRange<CGFloat>? {
        lock.lock()
        if let hit = variationWeightRange[psName] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        variationWeightRange[psName] = computed
        lock.unlock()
        return computed
    }

    func cachedAvailableWeights(for resolvedFamily: String, compute: () -> [CodeFontWeight]) -> [CodeFontWeight] {
        lock.lock()
        if let hit = availableWeights[resolvedFamily] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        availableWeights[resolvedFamily] = computed
        lock.unlock()
        return computed
    }

    func cachedInstalledFontFamiliesIfPresent() -> (all: [String], monospace: [String])? {
        lock.lock()
        let hit = installedFontFamilies
        lock.unlock()
        return hit
    }

    func cachedInstalledFontFamilies(
        compute: () -> (all: [String], monospace: [String])
    ) -> (all: [String], monospace: [String]) {
        lock.lock()
        if let hit = installedFontFamilies {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        if let existing = installedFontFamilies {
            lock.unlock()
            return existing
        }
        installedFontFamilies = computed
        lock.unlock()
        return computed
    }

    func cachedCTFont(key: CTFontKey, compute: () -> CTFont) -> CTFont {
        lock.lock()
        if let hit = ctFonts[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        if ctFonts.count >= maxFontEntries {
            ctFonts.removeAll(keepingCapacity: true)
        }
        ctFonts[key] = computed
        lock.unlock()
        return computed
    }

    func cachedSwiftUIFont(key: CTFontKey, compute: () -> Font) -> Font {
        lock.lock()
        if let hit = swiftUIFonts[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        if swiftUIFonts.count >= maxFontEntries {
            swiftUIFonts.removeAll(keepingCapacity: true)
        }
        swiftUIFonts[key] = computed
        lock.unlock()
        return computed
    }

    func cachedBoldDifference(key: BoldDiffKey, compute: () -> Bool) -> Bool {
        lock.lock()
        if let hit = boldDifferences[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        boldDifferences[key] = computed
        lock.unlock()
        return computed
    }

    func cachedCodeCTFont(key: CodeCTFontKey, compute: () -> CTFont) -> CTFont {
        lock.lock()
        if let hit = codeCTFonts[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        if codeCTFonts.count >= maxCodeFontEntries {
            codeCTFonts.removeAll(keepingCapacity: true)
        }
        codeCTFonts[key] = computed
        lock.unlock()
        return computed
    }

    func cachedCodeFontStruct(key: CodeFontStructKey, compute: () -> CodeFont) -> CodeFont {
        lock.lock()
        if let hit = codeFontStructs[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let computed = compute()
        lock.lock()
        if codeFontStructs.count >= maxCodeStructEntries {
            codeFontStructs.removeAll(keepingCapacity: true)
        }
        codeFontStructs[key] = computed
        lock.unlock()
        return computed
    }
}

/// Discovery, weight inspection, and CoreText/SwiftUI resolution for all installed font families (used for UI, Markdown, and code).
enum SystemFonts {
    /// Four-character OpenType `'wght'` variation axis identifier.
    static let wghtAxisTag: Int = 0x77676874

    struct FamilyMember: Sendable {
        let postScriptName: String
        let styleName: String
        let appKitWeight: Int
        let isItalic: Bool
        let parsedWeight: CodeFontWeight?
    }

    /// Clears all in-memory font resolution caches (for tests or manual refresh).
    static func clearCaches() {
        FontResolutionCache.shared.clearAll()
    }

    /// The regular face of an installed family; nil when no family has that name.
    static func regular(_ family: String, size: CGFloat) -> NSFont? {
        guard !family.isEmpty, !family.hasPrefix(".") else { return nil }
        let psName = FontResolutionCache.shared.cachedRegularPostScriptName(for: family) {
            guard let font = NSFont(descriptor: NSFontDescriptor(fontAttributes: [.family: family]), size: 12),
                  font.familyName == family else { return nil }
            return font.fontName
        }
        guard let psName else { return nil }
        return NSFont(name: psName, size: size)
    }

    /// Returns `family` when it resolves to an installed visible family, or `nil` for the system font.
    static func resolvedFamilyName(for family: String?) -> String? {
        guard let family, !family.isEmpty, !family.hasPrefix(".") else { return nil }
        return FontResolutionCache.shared.cachedResolvedFamily(for: family) {
            regular(family, size: 12) != nil ? family : nil
        }
    }

    /// All visible font families installed on the system, sorted by localised standard order.
    static func installed() -> [String] {
        installedFontFamilyLists().all
    }

    /// Discovers all visible and monospaced font families using thread-safe CoreText APIs and caches the result
    /// in `FontResolutionCache.shared` so repeated Settings opens incur zero scanning cost.
    static func installedFontFamilyLists() -> (all: [String], monospace: [String]) {
        FontResolutionCache.shared.cachedInstalledFontFamilies {
            let rawFamilies = (CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? [])
                .filter { !$0.hasPrefix(".") }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let probeCharacters = Array("iMW0.l_m ".utf16)
            var all: [String] = []
            var monospace: [String] = []
            all.reserveCapacity(rawFamilies.count)
            for family in rawFamilies {
                let descriptor = CTFontDescriptorCreateWithAttributes(
                    [kCTFontFamilyNameAttribute: family] as CFDictionary
                )
                let ctFont = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
                let resolvedFamily = CTFontCopyFamilyName(ctFont) as String
                guard resolvedFamily == family else { continue }
                all.append(family)
                if isCTFontMonospaced(ctFont, probeCharacters: probeCharacters) {
                    monospace.append(family)
                }
            }
            return (all, monospace)
        }
    }

    private static func isCTFontMonospaced(_ font: CTFont, probeCharacters: [UniChar]) -> Bool {
        var glyphs = [CGGlyph](repeating: 0, count: probeCharacters.count)
        guard CTFontGetGlyphsForCharacters(font, probeCharacters, &glyphs, probeCharacters.count) else { return false }
        var advances = [CGSize](repeating: .zero, count: glyphs.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        let width = advances[0].width
        return width > 0 && advances.allSatisfy { abs($0.width - width) < 0.01 }
    }

    /// Returns the cached `(all, monospace)` font family lists when already warmed, without scanning.
    static func cachedInstalledFontFamilyListsIfPresent() -> (all: [String], monospace: [String])? {
        FontResolutionCache.shared.cachedInstalledFontFamiliesIfPresent()
    }

    /// Prewarms the installed font family cache off the main thread so opening Settings is instant.
    static func prewarmInstalledFontFamiliesIfNeeded() {
        guard FontResolutionCache.shared.cachedInstalledFontFamiliesIfPresent() == nil else { return }
        _ = installedFontFamilyLists()
    }

    /// Returns cached font lists immediately when available, or scans off the main actor via CoreText.
    @MainActor
    static func loadInstalledFontFamiliesIncrementally(batchSize: Int = 32) async -> (all: [String], monospace: [String]) {
        _ = batchSize
        if let cached = FontResolutionCache.shared.cachedInstalledFontFamiliesIfPresent() {
            return cached
        }
        return await Task.detached(priority: .userInitiated) {
            installedFontFamilyLists()
        }.value
    }

    /// Parses a family's installed static members from `NSFontManager` (cached in memory).
    static func familyMembers(of family: String) -> [FamilyMember] {
        FontResolutionCache.shared.cachedFamilyMembers(of: family) {
            guard let rawMembers = NSFontManager.shared.availableMembers(ofFontFamily: family) else { return [] }
            return rawMembers.compactMap { entry in
                guard entry.count >= 4,
                      let psName = entry[0] as? String,
                      let styleName = entry[1] as? String,
                      let akWeight = entry[2] as? Int else { return nil }
                let traits = (entry[3] as? UInt) ?? (entry[3] as? Int).map { UInt(bitPattern: $0) } ?? 0
                let lowerStyle = styleName.lowercased()
                let isItalic = (traits & NSFontTraitMask.italicFontMask.rawValue) != 0
                    || lowerStyle.contains("italic")
                    || lowerStyle.contains("oblique")
                return FamilyMember(
                    postScriptName: psName,
                    styleName: styleName,
                    appKitWeight: akWeight,
                    isItalic: isItalic,
                    parsedWeight: parseWeight(fromStyle: styleName)
                )
            }
        }
    }

    /// Maps a font face's localized/OpenType style name (e.g. `"ExtraBold Italic"`, `"Semibold"`, `"Thin"`) to a
    /// canonical `CodeFontWeight`, or `nil` for custom optical names like `"Retina"`.
    static func parseWeight(fromStyle styleName: String) -> CodeFontWeight? {
        var token = styleName.lowercased()
        for strip in ["italic", "oblique", "slanted", "roman", "upright", "mono", "nerd", "font", " ", "-", "_"] {
            token = token.replacingOccurrences(of: strip, with: "")
        }
        switch token {
        case "", "regular", "normal", "book", "plain", "text":
            return .regular
        case "thin", "hairline":
            return .thin
        case "extralight", "ultralight", "xlight":
            return .extraLight
        case "light":
            return .light
        case "medium":
            return .medium
        case "semibold", "demibold", "demi":
            return .semiBold
        case "bold":
            return .bold
        case "extrabold", "ultrabold", "xbold", "heavy":
            return .extraBold
        case "black", "extrablack", "ultrablack":
            return .black
        default:
            return nil
        }
    }

    /// Returns the `[min, max]` range of a font's variable `'wght'` axis, if it has one (cached by PostScript name).
    static func variationWeightRange(of font: CTFont) -> ClosedRange<CGFloat>? {
        let psName = CTFontCopyPostScriptName(font) as String
        return FontResolutionCache.shared.cachedVariationWeightRange(forPostScriptName: psName) {
            guard let axes = CTFontCopyVariationAxes(font) as? [[CFString: Any]] else { return nil }
            for axis in axes {
                guard let tag = axis[kCTFontVariationAxisIdentifierKey] as? Int, tag == wghtAxisTag else { continue }
                guard let minVal = (axis[kCTFontVariationAxisMinimumValueKey] as? NSNumber)?.doubleValue,
                      let maxVal = (axis[kCTFontVariationAxisMaximumValueKey] as? NSNumber)?.doubleValue,
                      maxVal > minVal else { continue }
                return CGFloat(minVal)...CGFloat(maxVal)
            }
            return nil
        }
    }

    /// Detects the ordered weights genuinely available for a font family (or all 9 for the system font).
    static func availableWeights(forResolvedFamily resolved: String?) -> [CodeFontWeight] {
        guard let resolved else { return CodeFontWeight.allCases }
        return FontResolutionCache.shared.cachedAvailableWeights(for: resolved) {
            let members = familyMembers(of: resolved)
            guard !members.isEmpty else { return CodeFontWeight.allCases }

            let upright = members.filter { !$0.isItalic }
            let pool = upright.isEmpty ? members : upright

            let representative = pool.first { $0.parsedWeight == .regular } ?? pool[0]
            let repFont = CTFontCreateWithName(representative.postScriptName as CFString, 12, nil)
            if let range = variationWeightRange(of: repFont) {
                let matched = CodeFontWeight.allCases.filter {
                    $0.cssWeight >= range.lowerBound - 1 && $0.cssWeight <= range.upperBound + 1
                }
                return matched.isEmpty ? CodeFontWeight.allCases : matched
            }

            var found: Set<CodeFontWeight> = []
            for member in pool {
                if let parsed = member.parsedWeight {
                    found.insert(parsed)
                } else {
                    let face = CTFontCreateWithName(member.postScriptName as CFString, 12, nil)
                    let traits = CTFontCopyTraits(face) as? [CFString: Any]
                    if let ctWeight = (traits?[kCTFontWeightTrait] as? NSNumber)?.doubleValue {
                        let nearest = CodeFontWeight.allCases.min {
                            abs(Double($0.ctWeightTrait) - ctWeight) < abs(Double($1.ctWeightTrait) - ctWeight)
                        }
                        if let nearest { found.insert(nearest) }
                    }
                }
            }
            let ordered = CodeFontWeight.allCases.filter { found.contains($0) }
            return ordered.count > 1 ? ordered : CodeFontWeight.allCases
        }
    }

    /// Available weights for an arbitrary system font family (`nil` = system default font).
    static func availableWeights(for family: String?) -> [CodeFontWeight] {
        availableWeights(forResolvedFamily: resolvedFamilyName(for: family))
    }

    /// Maps any persisted weight to the closest available weight in `available`.
    static func nearestWeight(_ target: CodeFontWeight, in available: [CodeFontWeight]) -> CodeFontWeight {
        guard !available.isEmpty else { return target }
        if available.contains(target) { return target }
        return available.min { a, b in
            let da = abs(a.cssWeight - target.cssWeight)
            let db = abs(b.cssWeight - target.cssWeight)
            if da != db { return da < db }
            return a.cssWeight < b.cssWeight
        } ?? target
    }

    /// Resolves a CoreText face for any family (`nil` = system font), size, weight, italic polarity, and fallback design.
    static func resolveCTFont(
        family: String?,
        size: CGFloat,
        weight: CodeFontWeight = .regular,
        italic: Bool = false,
        design: Font.Design = .default
    ) -> CTFont {
        let resolved = resolvedFamilyName(for: family)
        let key = FontResolutionCache.CTFontKey(
            family: resolved,
            sizeCentis: FontResolutionCache.sizeCentis(size),
            weight: weight,
            italic: italic,
            designRaw: resolved == nil ? FontResolutionCache.designRaw(design) : 0
        )
        return FontResolutionCache.shared.cachedCTFont(key: key) {
            if let resolved {
                return resolveNamedFamily(resolved, size: size, weight: weight, italic: italic)
            }
            return resolveSystemFont(size: size, weight: weight, italic: italic, design: design)
        }
    }

    static func resolveNSFont(
        family: String?,
        size: CGFloat,
        weight: CodeFontWeight = .regular,
        italic: Bool = false,
        design: Font.Design = .default
    ) -> NSFont {
        resolveCTFont(family: family, size: size, weight: weight, italic: italic, design: design) as NSFont
    }

    static func swiftUIFont(
        family: String?,
        size: CGFloat,
        weight: CodeFontWeight = .regular,
        italic: Bool = false,
        design: Font.Design = .default
    ) -> Font {
        let resolved = resolvedFamilyName(for: family)
        if resolved == nil && !italic {
            return .system(size: size, weight: weight.swiftUIWeight, design: design)
        }
        let key = FontResolutionCache.CTFontKey(
            family: resolved,
            sizeCentis: FontResolutionCache.sizeCentis(size),
            weight: weight,
            italic: italic,
            designRaw: resolved == nil ? FontResolutionCache.designRaw(design) : 0
        )
        return FontResolutionCache.shared.cachedSwiftUIFont(key: key) {
            let ctFont = FontResolutionCache.shared.cachedCTFont(key: key) {
                if let resolved {
                    return resolveNamedFamily(resolved, size: size, weight: weight, italic: italic)
                }
                return resolveSystemFont(size: size, weight: weight, italic: italic, design: design)
            }
            return Font(ctFont)
        }
    }

    static func resolveSystemFont(
        size: CGFloat,
        weight: CodeFontWeight,
        italic: Bool,
        design: Font.Design = .default
    ) -> CTFont {
        let baseNS: NSFont
        if design == .monospaced {
            baseNS = NSFont.monospacedSystemFont(ofSize: size, weight: weight.nsWeight)
        } else {
            let sys = NSFont.systemFont(ofSize: size, weight: weight.nsWeight)
            let systemDesign: NSFontDescriptor.SystemDesign? = switch design {
            case .serif: .serif
            case .rounded: .rounded
            default: nil
            }
            if let systemDesign,
               let designedDesc = sys.fontDescriptor.withDesign(systemDesign) {
                let weightedDesc = designedDesc.addingAttributes([
                    .traits: [NSFontDescriptor.TraitKey.weight: weight.nsWeight],
                ])
                baseNS = NSFont(descriptor: weightedDesc, size: size) ?? sys
            } else {
                baseNS = sys
            }
        }
        let base: CTFont = baseNS
        guard italic else { return base }
        if let nativeItalic = CTFontCreateCopyWithSymbolicTraits(base, 0, nil, .traitItalic, .traitItalic) {
            return nativeItalic
        }
        return synthesizeOblique(from: base)
    }

    static func resolveNamedFamily(
        _ family: String,
        size: CGFloat,
        weight: CodeFontWeight,
        italic: Bool
    ) -> CTFont {
        let members = familyMembers(of: family)
        guard !members.isEmpty else {
            let fallback: CTFont = regular(family, size: size) ?? NSFont.systemFont(ofSize: size, weight: weight.nsWeight)
            return italic ? synthesizeOblique(from: fallback) : fallback
        }

        let polarityMatches = members.filter { $0.isItalic == italic }
        let candidates = polarityMatches.isEmpty ? members : polarityMatches
        let needsSyntheticItalic = italic && polarityMatches.isEmpty

        if let exactStatic = candidates.first(where: { $0.parsedWeight == weight }) {
            let face = CTFontCreateWithName(exactStatic.postScriptName as CFString, size, nil)
            return needsSyntheticItalic ? synthesizeOblique(from: face) : face
        }

        let representative = candidates.first { $0.parsedWeight == .regular } ?? candidates[0]
        let repFont = CTFontCreateWithName(representative.postScriptName as CFString, size, nil)
        if let range = variationWeightRange(of: repFont) {
            let clamped = min(range.upperBound, max(range.lowerBound, weight.cssWeight))
            let variations: [NSNumber: NSNumber] = [
                NSNumber(value: wghtAxisTag): NSNumber(value: Double(clamped)),
            ]
            let descriptor = CTFontDescriptorCreateWithAttributes([
                kCTFontVariationAttribute: variations,
            ] as CFDictionary)
            let varied = CTFontCreateCopyWithAttributes(repFont, size, nil, descriptor)
            return needsSyntheticItalic ? synthesizeOblique(from: varied) : varied
        }

        let chosen = candidates.min { a, b in
            weightDistance(of: a, to: weight, size: size) < weightDistance(of: b, to: weight, size: size)
        } ?? candidates[0]

        let face = (chosen.postScriptName == representative.postScriptName)
            ? repFont
            : CTFontCreateWithName(chosen.postScriptName as CFString, size, nil)
        return needsSyntheticItalic ? synthesizeOblique(from: face) : face
    }

    private static func weightDistance(
        of member: FamilyMember,
        to target: CodeFontWeight,
        size: CGFloat
    ) -> Double {
        if let parsed = member.parsedWeight {
            return abs(Double(parsed.cssWeight - target.cssWeight))
        }
        let face = CTFontCreateWithName(member.postScriptName as CFString, size, nil)
        let traits = CTFontCopyTraits(face) as? [CFString: Any]
        let ctWeight = (traits?[kCTFontWeightTrait] as? NSNumber)?.doubleValue
        let ctDistance = ctWeight.map { abs($0 - Double(target.ctWeightTrait)) * 400.0 }
        let akDistance = abs(Double(member.appKitWeight - target.appKitWeight)) * 50.0
        // Slight penalty (+5) so canonical named weights beat optical aliases like "Retina" on ties.
        return (ctDistance ?? akDistance) + Double(abs(member.appKitWeight - target.appKitWeight)) + 5.0
    }

    /// Synthesizes a clean ~12-degree oblique slant when a face has no native italic member.
    static func synthesizeOblique(from base: CTFont) -> CTFont {
        var matrix = CGAffineTransform(a: 1, b: 0, c: 0.21, d: 1, tx: 0, ty: 0)
        return CTFontCreateCopyWithAttributes(base, 0, &matrix, nil)
    }

    /// Returns `true` when `family` can visually distinguish `boldWeight` from `baseWeight` via a distinct face or `'wght'` axis.
    static func canRenderBoldDifference(
        family: String?,
        baseWeight: CodeFontWeight,
        boldWeight: CodeFontWeight,
        italic: Bool = false,
        design: Font.Design = .default
    ) -> Bool {
        let resolved: String? = (design == .monospaced)
            ? MonospaceFonts.resolvedFamilyName(for: family)
            : resolvedFamilyName(for: family)
        guard let resolved else { return true }
        let key = FontResolutionCache.BoldDiffKey(
            family: resolved,
            baseWeight: baseWeight,
            boldWeight: boldWeight,
            italic: italic,
            designRaw: FontResolutionCache.designRaw(design)
        )
        return FontResolutionCache.shared.cachedBoldDifference(key: key) {
            let effectiveBase = boldWeight.rank > baseWeight.rank ? baseWeight : .regular
            let baseFont = resolveCTFont(family: resolved, size: 12, weight: effectiveBase, italic: italic, design: design)
            let boldFont = resolveCTFont(family: resolved, size: 12, weight: boldWeight, italic: italic, design: design)
            let basePS = CTFontCopyPostScriptName(baseFont) as String
            let boldPS = CTFontCopyPostScriptName(boldFont) as String
            if basePS != boldPS { return true }
            if let range = variationWeightRange(of: baseFont) {
                let clampedBase = min(range.upperBound, max(range.lowerBound, effectiveBase.cssWeight))
                let clampedBold = min(range.upperBound, max(range.lowerBound, boldWeight.cssWeight))
                return clampedBold - clampedBase >= 80
            }
            return false
        }
    }
}

/// The monospace faces code and terminals are drawn in: a family picked in Settings, else JetBrains Mono when it is
/// installed, else the system's own monospace face. A picked family that is no longer installed counts as none.
enum MonospaceFonts {
    /// Four-character OpenType `'wght'` variation axis identifier.
    static let wghtAxisTag: Int = SystemFonts.wghtAxisTag

    typealias FamilyMember = SystemFonts.FamilyMember

    /// Cached check for bundled/installed JetBrains Mono Regular face.
    static var hasJetBrainsMonoRegular: Bool {
        FontResolutionCache.shared.cachedHasJetBrainsMonoRegular {
            NSFont(name: "JetBrainsMono-Regular", size: 12) != nil
        }
    }

    /// What "Default" stands for in Settings.
    static var defaultName: String {
        hasJetBrainsMonoRegular ? "JetBrains Mono" : "SF Mono"
    }

    /// Resolves a Settings family choice to an installed named family, or `nil` when using the system monospaced font.
    static func resolvedFamilyName(for family: String?) -> String? {
        if let resolved = SystemFonts.resolvedFamilyName(for: family) {
            return resolved
        }
        return FontResolutionCache.shared.cachedDefaultMonospaceFamily {
            if let jb = NSFont(name: "JetBrainsMono-Regular", size: 12), let name = jb.familyName, !name.hasPrefix(".") {
                return name
            }
            if regular("JetBrains Mono", size: 12) != nil { return "JetBrains Mono" }
            return nil
        }
    }

    static func font(family: String?, size: CGFloat) -> NSFont {
        if let family, let font = regular(family, size: size) { return font }
        return NSFont(name: "JetBrainsMono-Regular", size: size)
            ?? NSFont(name: "JetBrains Mono", size: size)
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The regular face of an installed family; nil when no family has that name.
    static func regular(_ family: String, size: CGFloat) -> NSFont? {
        SystemFonts.regular(family, size: size)
    }

    /// The installed families code can be drawn in, by name: those whose letters, digits and punctuation all have
    /// one width (the canvas puts characters in columns). Cached in `FontResolutionCache.shared`.
    static func installed() -> [String] {
        SystemFonts.installedFontFamilyLists().monospace
    }

    /// Measured rather than read from the font's flags: some faces flagged monospace have Latin letters of
    /// different widths, and patched faces (Nerd Fonts) may lose the flag although their letters keep one width.
    static func isMonospaced(_ font: NSFont) -> Bool {
        let characters = Array("iMW0.l_m ".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        guard CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count) else { return false }
        var advances = [CGSize](repeating: .zero, count: glyphs.count)
        CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        let width = advances[0].width
        return width > 0 && advances.allSatisfy { abs($0.width - width) < 0.01 }
    }

    static func familyMembers(of family: String) -> [FamilyMember] {
        SystemFonts.familyMembers(of: family)
    }

    static func parseWeight(fromStyle styleName: String) -> CodeFontWeight? {
        SystemFonts.parseWeight(fromStyle: styleName)
    }

    static func variationWeightRange(of font: CTFont) -> ClosedRange<CGFloat>? {
        SystemFonts.variationWeightRange(of: font)
    }

    /// Detects the ordered weights genuinely available for a font family.
    /// Variable fonts with a `'wght'` axis expose all weights within `[min, max]`, the system monospaced font exposes
    /// all 9 weights, and static families expose their distinct installed weights (falling back to all 9 if only 1).
    static func availableWeights(for family: String?) -> [CodeFontWeight] {
        SystemFonts.availableWeights(forResolvedFamily: resolvedFamilyName(for: family))
    }

    /// Maps any persisted weight to the closest available weight in `available`.
    static func nearestWeight(_ target: CodeFontWeight, in available: [CodeFontWeight]) -> CodeFontWeight {
        SystemFonts.nearestWeight(target, in: available)
    }
}

/// Font and derived metrics for code rendering.
struct CodeFont: Equatable {
    let font: NSFont
    let regularFont: CTFont
    let boldFont: CTFont
    let italicFont: CTFont
    let boldItalicFont: CTFont
    let size: CGFloat
    let mainWeight: CodeFontWeight
    let boldWeight: CodeFontWeight
    let ligatures: Bool
    let lineHeight: CGFloat
    let baseline: CGFloat
    let charWidth: CGFloat

    /// `family`: a family picked in Settings, or nil for the default face.
    init(
        size: CGFloat,
        family: String? = nil,
        mainWeight: CodeFontWeight = .regular,
        boldWeight: CodeFontWeight = .bold,
        ligatures: Bool = true
    ) {
        self.size = size
        self.mainWeight = mainWeight
        self.boldWeight = boldWeight
        self.ligatures = ligatures

        let regular = Self.resolveFont(family: family, size: size, weight: mainWeight, italic: false, ligatures: ligatures)
        let bold = Self.resolveFont(family: family, size: size, weight: boldWeight, italic: false, ligatures: ligatures)
        let italic = Self.resolveFont(family: family, size: size, weight: mainWeight, italic: true, ligatures: ligatures)
        let boldItalic = Self.resolveFont(family: family, size: size, weight: boldWeight, italic: true, ligatures: ligatures)

        regularFont = regular
        boldFont = bold
        italicFont = italic
        boldItalicFont = boldItalic
        font = regular as NSFont
        lineHeight = (size * 1.5).rounded()
        let ascent = CTFontGetAscent(regular), descent = CTFontGetDescent(regular)
        baseline = ((lineHeight - (ascent + descent)) / 2 + ascent).rounded()
        charWidth = ("0" as NSString).size(withAttributes: [.font: regular as NSFont]).width
    }

    func ctFont(bold: Bool, italic: Bool) -> CTFont {
        switch (bold, italic) {
        case (false, false): return regularFont
        case (true, false): return boldFont
        case (false, true): return italicFont
        case (true, true): return boldItalicFont
        }
    }

    /// Resolves an exact CoreText face for the given family, size, weight, italic polarity, and ligature setting (cached in memory).
    static func resolveFont(
        family: String?,
        size: CGFloat,
        weight: CodeFontWeight,
        italic: Bool,
        ligatures: Bool = true
    ) -> CTFont {
        let familyName = MonospaceFonts.resolvedFamilyName(for: family)
        let key = FontResolutionCache.CodeCTFontKey(
            family: familyName,
            sizeCentis: FontResolutionCache.sizeCentis(size),
            weight: weight,
            italic: italic,
            ligatures: ligatures
        )
        return FontResolutionCache.shared.cachedCodeCTFont(key: key) {
            let resolved: CTFont
            if let familyName {
                resolved = SystemFonts.resolveNamedFamily(familyName, size: size, weight: weight, italic: italic)
            } else {
                resolved = SystemFonts.resolveSystemFont(size: size, weight: weight, italic: italic, design: .monospaced)
            }
            return applyLigatures(to: resolved, enabled: ligatures)
        }
    }

    /// Enables or explicitly disables CoreText + OpenType programming ligatures (`liga` and `calt`).
    private static func applyLigatures(to font: CTFont, enabled: Bool) -> CTFont {
        let features: [[CFString: Any]] = [
            [
                kCTFontFeatureTypeIdentifierKey: kLigaturesType,
                kCTFontFeatureSelectorIdentifierKey: enabled ? kCommonLigaturesOnSelector : kCommonLigaturesOffSelector,
            ],
            [
                kCTFontFeatureTypeIdentifierKey: kContextualAlternatesType,
                kCTFontFeatureSelectorIdentifierKey: enabled ? kContextualAlternatesOnSelector : kContextualAlternatesOffSelector,
            ],
            [
                kCTFontOpenTypeFeatureTag: "liga",
                kCTFontOpenTypeFeatureValue: enabled ? 1 : 0,
            ],
            [
                kCTFontOpenTypeFeatureTag: "calt",
                kCTFontOpenTypeFeatureValue: enabled ? 1 : 0,
            ],
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFeatureSettingsAttribute: features,
        ] as CFDictionary)
        return CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
    }

    /// The code font Settings asks for (cached by settings parameters).
    @MainActor
    static func current(_ settings: Settings = .shared) -> CodeFont {
        let size = settings.fontSize
        let family = settings.codeFontFamily
        let mainWeight = settings.codeFontMainWeight
        let boldWeight = settings.codeFontBoldWeight
        let ligatures = settings.codeFontLigatures
        let key = FontResolutionCache.CodeFontStructKey(
            family: family,
            sizeCentis: FontResolutionCache.sizeCentis(size),
            mainWeight: mainWeight,
            boldWeight: boldWeight,
            ligatures: ligatures
        )
        return FontResolutionCache.shared.cachedCodeFontStruct(key: key) {
            CodeFont(
                size: size,
                family: family,
                mainWeight: mainWeight,
                boldWeight: boldWeight,
                ligatures: ligatures
            )
        }
    }

    static func == (a: CodeFont, b: CodeFont) -> Bool {
        a.size == b.size
            && a.mainWeight == b.mainWeight
            && a.boldWeight == b.boldWeight
            && a.ligatures == b.ligatures
            && (CTFontCopyPostScriptName(a.regularFont) as String) == (CTFontCopyPostScriptName(b.regularFont) as String)
            && (CTFontCopyPostScriptName(a.boldFont) as String) == (CTFontCopyPostScriptName(b.boldFont) as String)
    }
}

/// Interface metrics. Sizes in the views are written for the default 13 pt interface font and
/// scaled from there, so one setting resizes every list, header and popup together.
///
/// The scale is read from the observable settings, so any view body that asks for a font or a
/// metric is re-evaluated automatically when the setting changes.
@MainActor
enum UI {
    static let baseFontSize: CGFloat = 13

    static var scale: CGFloat { CGFloat(Settings.shared.uiFontSize) / baseFontSize }

    /// A length that should grow with the interface font (row heights, icon boxes), in whole points.
    static func s(_ value: CGFloat) -> CGFloat { (value * scale).rounded() }
}

extension Font {
    /// Interface text. `size` is the size at the default interface font size.
    @MainActor
    static func ui(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        let settings = Settings.shared
        let effectiveWeight = CodeFontWeight.effectiveWeight(requested: weight, base: settings.uiFontWeight)
        return SystemFonts.swiftUIFont(
            family: design == .default ? settings.uiFontFamily : nil,
            size: size * UI.scale,
            weight: effectiveWeight,
            design: design
        )
    }

    /// The UI's monospace face, matching the code canvas.
    @MainActor
    static func code(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        let scaled = size * UI.scale
        if let family = Settings.shared.codeFontFamily,
           !family.isEmpty, !family.hasPrefix("."),
           let psName = FontResolutionCache.shared.cachedRegularPostScriptName(for: family, compute: {
               guard let font = NSFont(descriptor: NSFontDescriptor(fontAttributes: [.family: family]), size: 12),
                     font.familyName == family else { return nil }
               return font.fontName
           }) {
            return .custom(psName, size: scaled).weight(weight)
        }
        if MonospaceFonts.hasJetBrainsMonoRegular {
            return .custom("JetBrains Mono", size: scaled).weight(weight)
        }
        return .system(size: scaled, weight: weight, design: .monospaced)
    }
}

extension NSFont {
    /// Interface text as `NSFont`, following the user's configured UI font family, size scale, and base weight.
    @MainActor
    static func ui(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> NSFont {
        let settings = Settings.shared
        let effectiveWeight = CodeFontWeight.effectiveWeight(requested: weight, base: settings.uiFontWeight)
        return SystemFonts.resolveNSFont(
            family: design == .default ? settings.uiFontFamily : nil,
            size: size * UI.scale,
            weight: effectiveWeight,
            design: design
        )
    }
}
