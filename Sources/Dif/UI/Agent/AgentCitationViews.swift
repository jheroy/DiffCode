import AppKit
import SwiftUI

// MARK: - Inline Composer Attachment Cells & Attachments

/// Inline `NSTextAttachmentCell` rendering a `t3-citation://v1/...` quote chip inside `AlmaComposerEditor`.
final class CitationReferenceAttachmentCell: NSTextAttachmentCell {
    nonisolated let citation: AssistantCitation
    nonisolated let fontScale: CGFloat

    init(citation: AssistantCitation, fontScale: CGFloat) {
        self.citation = citation
        self.fontScale = fontScale
        super.init(textCell: citation.chipTitle)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private nonisolated var pillFont: NSFont {
        NSFont.systemFont(ofSize: 11.5 * fontScale, weight: .medium)
    }

    private nonisolated var hasComment: Bool {
        !(citation.comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private nonisolated func displayLabelAndWidth() -> (title: String, textWidth: CGFloat) {
        let maxTextWidth = 230 * fontScale
        let attrs: [NSAttributedString.Key: Any] = [.font: pillFont]
        let commentSuffix = hasComment ? " · ✎" : ""
        let raw = citation.chipTitle + commentSuffix
        let fullWidth = (raw as NSString).size(withAttributes: attrs).width
        if fullWidth <= maxTextWidth {
            return (raw, ceil(fullWidth))
        }
        var end = max(1, raw.count - commentSuffix.count)
        while end > 1 {
            let candidate = String(raw.prefix(end)) + "…" + commentSuffix
            let w = (candidate as NSString).size(withAttributes: attrs).width
            if w <= maxTextWidth {
                return (candidate, ceil(w))
            }
            end -= 1
        }
        return ("…" + commentSuffix, ceil((("…" + commentSuffix) as NSString).size(withAttributes: attrs).width))
    }

    override func cellSize() -> NSSize {
        let font = pillFont
        let (_, textWidth) = displayLabelAndWidth()
        let iconSize = 10 * fontScale
        let hPad = 6 * fontScale
        let gap = 4 * fontScale
        let width = hPad * 2 + iconSize + gap + textWidth
        let height = ceil(font.ascender - font.descender) + 4
        return NSSize(width: width, height: height)
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: pillFont.descender - 1.5)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let isDark = controlView?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let baseColor = hasComment ? NSColor.systemOrange : NSColor.controlAccentColor
        let fillColor = baseColor.withAlphaComponent(isDark ? 0.22 : 0.12)
        let strokeColor = baseColor.withAlphaComponent(isDark ? 0.52 : 0.38)
        let fgColor = isDark
            ? (hasComment ? NSColor(hex: 0xFDBA74) : NSColor(hex: 0x93C5FD))
            : (hasComment ? NSColor(hex: 0xC2410C) : NSColor(hex: 0x1D4ED8))

        let pillRect = cellFrame.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 5.5, yRadius: 5.5)
        fillColor.setFill()
        path.fill()
        strokeColor.setStroke()
        path.lineWidth = 0.75
        path.stroke()

        let hPad = 6 * fontScale
        let iconSize = 10 * fontScale
        let gap = 4 * fontScale

        if let symbol = NSImage(systemSymbolName: "quote.opening", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 9.0 * fontScale, weight: .semibold)
            let configured = symbol.withSymbolConfiguration(config) ?? symbol
            configured.isTemplate = true
            let iconRect = NSRect(
                x: pillRect.minX + hPad,
                y: pillRect.midY - iconSize * 0.5,
                width: iconSize,
                height: iconSize
            )
            fgColor.set()
            configured.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }

        let (title, _) = displayLabelAndWidth()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: pillFont,
            .foregroundColor: fgColor,
        ]
        let textSize = (title as NSString).size(withAttributes: attrs)
        let textRect = NSRect(
            x: pillRect.minX + hPad + iconSize + gap,
            y: pillRect.midY - textSize.height * 0.5,
            width: textSize.width,
            height: textSize.height
        )
        (title as NSString).draw(in: textRect, withAttributes: attrs)
    }
}

/// Inline `NSTextAttachment` carrying `AssistantCitation` inside `AlmaComposerEditor`.
final class CitationReferenceTextAttachment: NSTextAttachment {
    let citation: AssistantCitation

    @MainActor
    init(citation: AssistantCitation, fontScale: CGFloat) {
        self.citation = citation
        super.init(data: nil, ofType: nil)
        self.attachmentCell = CitationReferenceAttachmentCell(citation: citation, fontScale: fontScale)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Inline `NSTextAttachmentCell` rendering a `t3-context://v1/thread/...` side-chat chip inside `AlmaComposerEditor`.
final class ThreadContextAttachmentCell: NSTextAttachmentCell {
    nonisolated let reference: AssistantCitationCodec.ThreadLinkReference
    nonisolated let fontScale: CGFloat

    init(reference: AssistantCitationCodec.ThreadLinkReference, fontScale: CGFloat) {
        self.reference = reference
        self.fontScale = fontScale
        super.init(textCell: reference.title)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private nonisolated var pillFont: NSFont {
        NSFont.systemFont(ofSize: 11.5 * fontScale, weight: .semibold)
    }

    private nonisolated func displayLabelAndWidth() -> (title: String, textWidth: CGFloat) {
        let maxTextWidth = 220 * fontScale
        let attrs: [NSAttributedString.Key: Any] = [.font: pillFont]
        let raw = reference.title.isEmpty ? "Side Chat" : reference.title
        let fullWidth = (raw as NSString).size(withAttributes: attrs).width
        if fullWidth <= maxTextWidth {
            return (raw, ceil(fullWidth))
        }
        var end = raw.count
        while end > 1 {
            let candidate = String(raw.prefix(end)) + "…"
            let w = (candidate as NSString).size(withAttributes: attrs).width
            if w <= maxTextWidth {
                return (candidate, ceil(w))
            }
            end -= 1
        }
        return ("…", ceil(("…" as NSString).size(withAttributes: attrs).width))
    }

    override func cellSize() -> NSSize {
        let font = pillFont
        let (_, textWidth) = displayLabelAndWidth()
        let iconSize = 10.5 * fontScale
        let hPad = 6 * fontScale
        let gap = 4 * fontScale
        let width = hPad * 2 + iconSize + gap + textWidth
        let height = ceil(font.ascender - font.descender) + 4
        return NSSize(width: width, height: height)
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: pillFont.descender - 1.5)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let isDark = controlView?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let fillColor = NSColor.systemIndigo.withAlphaComponent(isDark ? 0.24 : 0.13)
        let strokeColor = NSColor.systemIndigo.withAlphaComponent(isDark ? 0.54 : 0.38)
        let fgColor = isDark ? NSColor(hex: 0xA5B4FC) : NSColor(hex: 0x4338CA)

        let pillRect = cellFrame.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 5.5, yRadius: 5.5)
        fillColor.setFill()
        path.fill()
        strokeColor.setStroke()
        path.lineWidth = 0.75
        path.stroke()

        let hPad = 6 * fontScale
        let iconSize = 10.5 * fontScale
        let gap = 4 * fontScale

        if let symbol = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 9.0 * fontScale, weight: .semibold)
            let configured = symbol.withSymbolConfiguration(config) ?? symbol
            configured.isTemplate = true
            let iconRect = NSRect(
                x: pillRect.minX + hPad,
                y: pillRect.midY - iconSize * 0.5,
                width: iconSize,
                height: iconSize
            )
            fgColor.set()
            configured.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }

        let (title, _) = displayLabelAndWidth()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: pillFont,
            .foregroundColor: fgColor,
        ]
        let textSize = (title as NSString).size(withAttributes: attrs)
        let textRect = NSRect(
            x: pillRect.minX + hPad + iconSize + gap,
            y: pillRect.midY - textSize.height * 0.5,
            width: textSize.width,
            height: textSize.height
        )
        (title as NSString).draw(in: textRect, withAttributes: attrs)
    }
}

/// Inline `NSTextAttachment` carrying a referenced thread (`t3-context://v1/thread/...`) inside `AlmaComposerEditor`.
final class ThreadContextReferenceTextAttachment: NSTextAttachment {
    let reference: AssistantCitationCodec.ThreadLinkReference

    @MainActor
    init(reference: AssistantCitationCodec.ThreadLinkReference, fontScale: CGFloat) {
        self.reference = reference
        super.init(data: nil, ofType: nil)
        self.attachmentCell = ThreadContextAttachmentCell(reference: reference, fontScale: fontScale)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - Composer Citation Comment Editor Popover

struct AlmaComposerCitationCommentSheet: View {
    let citation: AssistantCitation
    let onSaveComment: (String?) -> Void
    let onRemove: () -> Void
    let onJumpToSource: () -> Void
    let onDismiss: () -> Void

    @State private var draftComment: String
    @FocusState private var commentFocused: Bool

    init(
        citation: AssistantCitation,
        onSaveComment: @escaping (String?) -> Void,
        onRemove: @escaping () -> Void,
        onJumpToSource: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.citation = citation
        self.onSaveComment = onSaveComment
        self.onRemove = onRemove
        self.onJumpToSource = onJumpToSource
        self.onDismiss = onDismiss
        _draftComment = State(initialValue: citation.comment ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "quote.opening")
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text(L("Quoted Excerpt", "引用片段"))
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(Color.difText)
                Spacer()
                Button {
                    onJumpToSource()
                } label: {
                    Label(L("Locate", "定位原文"), systemImage: "arrow.up.right.circle")
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(Color.difAccent)
                }
                .buttonStyle(.plain)
                .difHelp(L("Jump to the source message", "跳转到引用的原始回复"))

                Button {
                    onRemove()
                } label: {
                    Image(systemName: "trash")
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difRemoved)
                }
                .buttonStyle(.plain)
                .difHelp(L("Remove citation", "移除此引用"))
            }

            ScrollView {
                Text(citation.text)
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 92)
            .padding(7)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difPanel.opacity(0.75)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.7))

            HStack(spacing: 6) {
                TextField(
                    L("Add a comment or instruction for this quote…", "为这段引用添加批注或说明（可选，Enter 保存）…"),
                    text: $draftComment
                )
                .textFieldStyle(.plain)
                .font(.ui(size: 11.5))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difElevated))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.8))
                .focused($commentFocused)
                .onSubmit {
                    saveAndClose()
                }

                Button(L("Done", "确定")) {
                    saveAndClose()
                }
                .buttonStyle(.plain)
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(Color.difAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .liquidGlassControl(.accent, in: Capsule())
            }
        }
        .padding(11)
        .frame(width: 340)
        .onAppear {
            commentFocused = true
        }
        .onExitCommand {
            onDismiss()
        }
    }

    private func saveAndClose() {
        let trimmed = draftComment.trimmingCharacters(in: .whitespacesAndNewlines)
        onSaveComment(trimmed.isEmpty ? nil : trimmed)
    }
}

// MARK: - User Bubble Citation & Side-Chat Reference Cards

struct AlmaUserCitationCardStrip: View {
    let citations: [AssistantCitation]
    let threadReferences: [AssistantCitationCodec.ThreadLinkReference]
    var onNavigateToCitation: ((AssistantCitation) -> Void)? = nil
    var onOpenThreadReference: ((AssistantCitationCodec.ThreadLinkReference) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(citations) { citation in
                Button {
                    onNavigateToCitation?(citation)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Image(systemName: "quote.opening")
                                .font(.ui(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                            Text(citation.sourceOrigin == .sideChat
                                 ? L("Side Chat Quote", "旁聊引用")
                                 : L("Quoted Reply", "引用片段"))
                                .font(.ui(size: 10, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right")
                                .font(.ui(size: 9, weight: .semibold))
                                .foregroundStyle(Color.difText3)
                        }

                        Text(citationPreview(citation))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText2)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if let comment = citation.comment?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !comment.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: "text.bubble")
                                    .font(.ui(size: 9))
                                    .foregroundStyle(Color.orange)
                                Text(comment)
                                    .font(.ui(size: 10.5, weight: .medium))
                                    .foregroundStyle(Color.difText)
                                    .lineLimit(2)
                            }
                            .padding(.top, 1)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.difAccent.opacity(isDark ? 0.11 : 0.07))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.difAccent.opacity(isDark ? 0.28 : 0.22), lineWidth: 0.75)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .difHelp(L("Jump to the quoted message", "点击跳转回溯到引用消息"))
            }

            ForEach(threadReferences, id: \.contextID) { ref in
                Button {
                    onOpenThreadReference?(ref)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.ui(size: 10, weight: .semibold))
                            .foregroundStyle(isDark ? Color(NSColor(hex: 0xA5B4FC)) : Color(NSColor(hex: 0x4338CA)))
                        Text(ref.title)
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(L("Open Side Chat", "查看旁聊"))
                            .font(.ui(size: 9.5, weight: .medium))
                            .foregroundStyle(Color.difText3)
                        Image(systemName: "chevron.right")
                            .font(.ui(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.indigo.opacity(isDark ? 0.16 : 0.09))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.indigo.opacity(isDark ? 0.34 : 0.24), lineWidth: 0.75)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .difHelp(L("Reopen this referenced side chat", "点击展开查看引用的旁聊记录"))
            }
        }
    }

    private func citationPreview(_ citation: AssistantCitation) -> String {
        let p = citation.prefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let s = citation.suffix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let body = citation.text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let clamped = body.count > 160 ? String(body.prefix(159)) + "…" : body
        let prefixDots = p.isEmpty ? "" : "…"
        let suffixDots = s.isEmpty ? "" : "…"
        return "\(prefixDots)\(clamped)\(suffixDots)"
    }
}
