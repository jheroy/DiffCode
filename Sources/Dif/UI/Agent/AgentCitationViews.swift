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
        citation.singleLineComment != nil
    }

    nonisolated func pillDisplayParts() -> (text: String, suffix: String, maxTextWidth: CGFloat) {
        let quote = citation.chipTitle
        guard let comment = citation.singleLineComment else {
            return (quote, "", 230 * fontScale)
        }
        let maxPillTextWidth = 340 * fontScale
        let quoteWidth = (quote as NSString).size(withAttributes: [.font: pillFont]).width
        let commentBudget = max(160 * fontScale, maxPillTextWidth - min(quoteWidth, 160 * fontScale))
        let (boundedSuffix, _) = InlineComposerPillRenderer.truncatedTextAndWidth(
            text: " · ✎ \(comment)",
            maxTextWidth: commentBudget,
            font: pillFont
        )
        return (quote, boundedSuffix, maxPillTextWidth)
    }

    override func cellSize() -> NSSize {
        let parts = pillDisplayParts()
        return InlineComposerPillRenderer.size(
            text: parts.text,
            suffix: parts.suffix,
            maxTextWidth: parts.maxTextWidth,
            font: pillFont,
            iconSize: 10 * fontScale,
            horizontalPadding: 6 * fontScale,
            gap: 4 * fontScale
        )
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: InlineComposerPillRenderer.baselineOffset(font: pillFont))
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let isDark = InlineComposerPillRenderer.isDarkAppearance(in: controlView)
        let baseColor = hasComment ? NSColor.systemOrange : NSColor.controlAccentColor
        let fgColor = isDark
            ? (hasComment ? NSColor(hex: 0xFDBA74) : NSColor(hex: 0x93C5FD))
            : (hasComment ? NSColor(hex: 0xC2410C) : NSColor(hex: 0x1D4ED8))
        let parts = pillDisplayParts()
        InlineComposerPillRenderer.draw(
            in: cellFrame,
            style: .init(
                text: parts.text,
                suffix: parts.suffix,
                maxTextWidth: parts.maxTextWidth,
                font: pillFont,
                symbolName: "quote.opening",
                symbolPointSize: 9.0 * fontScale,
                iconSize: 10 * fontScale,
                horizontalPadding: 6 * fontScale,
                gap: 4 * fontScale,
                cornerRadius: 5.5,
                fillColor: baseColor.withAlphaComponent(isDark ? 0.22 : 0.12),
                strokeColor: baseColor.withAlphaComponent(isDark ? 0.52 : 0.38),
                foregroundColor: fgColor
            )
        )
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

    private nonisolated var rawTitle: String {
        reference.title.isEmpty ? "Side Chat" : reference.title
    }

    override func cellSize() -> NSSize {
        InlineComposerPillRenderer.size(
            text: rawTitle,
            maxTextWidth: 220 * fontScale,
            font: pillFont,
            iconSize: 10.5 * fontScale,
            horizontalPadding: 6 * fontScale,
            gap: 4 * fontScale
        )
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: InlineComposerPillRenderer.baselineOffset(font: pillFont))
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let isDark = InlineComposerPillRenderer.isDarkAppearance(in: controlView)
        InlineComposerPillRenderer.draw(
            in: cellFrame,
            style: .init(
                text: rawTitle,
                suffix: "",
                maxTextWidth: 220 * fontScale,
                font: pillFont,
                symbolName: "bubble.left.and.bubble.right.fill",
                symbolPointSize: 9.0 * fontScale,
                iconSize: 10.5 * fontScale,
                horizontalPadding: 6 * fontScale,
                gap: 4 * fontScale,
                cornerRadius: 5.5,
                fillColor: NSColor.systemIndigo.withAlphaComponent(isDark ? 0.24 : 0.13),
                strokeColor: NSColor.systemIndigo.withAlphaComponent(isDark ? 0.54 : 0.38),
                foregroundColor: isDark ? NSColor(hex: 0xA5B4FC) : NSColor(hex: 0x4338CA)
            )
        )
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

// MARK: - Multiline Annotation Editor (AppKit NSTextView)

/// Multiline AppKit text editor for citation annotations: opens with 3 lines of vertical space,
/// grows smoothly up to `maxLines`, scrolls internally for arbitrarily long comments, and preserves
/// CJK IME composition without length caps or layout clipping.
struct AlmaMultilineAnnotationEditor: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var fontSize: CGFloat = 12
    var minLines: Int = 3
    var maxLines: Int = 6
    var focusToken: Int = 0
    var onHeightChange: ((CGFloat) -> Void)? = nil
    var onFocusChange: ((Bool) -> Void)? = nil
    var onSubmit: () -> Void
    var onCancel: () -> Void

    private static let horizontalInset: CGFloat = 8
    private static let verticalInset: CGFloat = 6

    static func defaultHeight(forLines lines: Int, fontSize: CGFloat = 12) -> CGFloat {
        let font = NSFont.ui(size: fontSize)
        let lm = NSLayoutManager()
        let lineHeight = max(
            ceil(lm.defaultLineHeight(for: font)),
            ceil(font.ascender - font.descender + font.leading)
        )
        return ceil(lineHeight * CGFloat(max(1, lines)) + verticalInset * 2)
    }

    final class TextView: UndoIsolatedTextView {
        var placeholder: String = "" { didSet { if oldValue != placeholder { needsDisplay = true } } }
        var placeholderFontSize: CGFloat = 12
        var onSubmit: (() -> Void)?
        var onCancel: (() -> Void)?
        var onFocusChange: ((Bool) -> Void)?
        var onContentLayoutChange: (() -> Void)?

        override func keyDown(with event: NSEvent) {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (event.keyCode == 36 || event.keyCode == 76), !hasMarkedText() {
                if flags.contains(.shift) || flags.contains(.option) {
                    super.keyDown(with: event)
                } else {
                    onSubmit?()
                }
                return
            }
            if event.keyCode == 53, !hasMarkedText() {
                onCancel?()
                return
            }
            super.keyDown(with: event)
        }

        override func layout() {
            super.layout()
            onContentLayoutChange?()
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }
            let pad = textContainer?.lineFragmentPadding ?? 0
            let drawRect = NSRect(
                x: textContainerOrigin.x + pad,
                y: textContainerOrigin.y,
                width: max(40, bounds.width - (textContainerOrigin.x + pad) * 2),
                height: max(20, bounds.height - textContainerOrigin.y * 2)
            )
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.ui(size: placeholderFontSize),
                .foregroundColor: Palette.textTertiary,
            ]
            (placeholder as NSString).draw(
                with: drawRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { onFocusChange?(true) }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted {
                onFocusChange?(false)
                needsDisplay = true
            }
            return accepted
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AlmaMultilineAnnotationEditor
        var lastFocusToken: Int = Int.min
        var lastReportedHeight: CGFloat = 0

        init(_ parent: AlmaMultilineAnnotationEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? TextView else { return }
            if !view.hasMarkedText(), parent.text != view.string {
                parent.text = view.string
            }
            view.needsDisplay = true
            recomputeHeight(for: view)
        }

        func recomputeHeight(for view: TextView) {
            guard view.bounds.width > 8,
                  let layoutManager = view.layoutManager,
                  let textContainer = view.textContainer else { return }
            let targetWidth = max(1, view.bounds.width - view.textContainerInset.width * 2)
            if abs(textContainer.containerSize.width - targetWidth) > 0.5 {
                textContainer.containerSize = NSSize(width: targetWidth, height: .greatestFiniteMagnitude)
            }
            layoutManager.ensureLayout(for: textContainer)
            let used = layoutManager.usedRect(for: textContainer).height + view.textContainerInset.height * 2
            let minH = AlmaMultilineAnnotationEditor.defaultHeight(forLines: parent.minLines, fontSize: parent.fontSize)
            let maxH = AlmaMultilineAnnotationEditor.defaultHeight(forLines: parent.maxLines, fontSize: parent.fontSize)
            let clamped = min(max(minH, maxH), max(minH, ceil(used)))
            if abs(clamped - lastReportedHeight) > 0.5 {
                lastReportedHeight = clamped
                let callback = parent.onHeightChange
                DispatchQueue.main.async {
                    callback?(clamped)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let view = TextView()
        view.delegate = context.coordinator
        view.drawsBackground = false
        view.isEditable = true
        view.isSelectable = true
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textContainerInset = NSSize(width: Self.horizontalInset, height: Self.verticalInset)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.lineFragmentPadding = 0
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        configure(view, coordinator: context.coordinator)
        view.string = text
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TextView else { return }
        context.coordinator.parent = self
        configure(view, coordinator: context.coordinator)
        if !view.hasMarkedText(), view.string != text {
            view.setProgrammaticString(text)
            view.needsDisplay = true
        }
        context.coordinator.recomputeHeight(for: view)
        if context.coordinator.lastFocusToken != focusToken {
            let isInitial = context.coordinator.lastFocusToken == Int.min
            context.coordinator.lastFocusToken = focusToken
            if focusToken > 0 || isInitial {
                DispatchQueue.main.async {
                    guard let window = view.window, window.firstResponder !== view else { return }
                    window.makeFirstResponder(view)
                    let end = (view.string as NSString).length
                    view.setSelectedRange(NSRange(location: end, length: 0))
                }
            }
        }
    }

    private func configure(_ view: TextView, coordinator: Coordinator) {
        let font = NSFont.ui(size: fontSize)
        if view.font != font { view.font = font }
        view.textColor = Palette.textPrimary
        view.insertionPointColor = Palette.accent
        view.typingAttributes = [.font: font, .foregroundColor: Palette.textPrimary]
        view.placeholder = placeholder
        view.placeholderFontSize = fontSize
        view.onSubmit = onSubmit
        view.onCancel = onCancel
        view.onFocusChange = onFocusChange
        view.onContentLayoutChange = { [weak coordinator, weak view] in
            guard let coordinator, let view else { return }
            coordinator.recomputeHeight(for: view)
        }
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
    @State private var editorHeight: CGFloat = AlmaMultilineAnnotationEditor.defaultHeight(forLines: 3)
    @State private var isEditorFocused: Bool = false
    @State private var focusToken: Int = 1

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

            AlmaMultilineAnnotationEditor(
                text: $draftComment,
                placeholder: L(
                    "Add a comment or instruction for this quote…",
                    "为这段引用添加批注或说明（可选）…"
                ),
                fontSize: 11.5,
                minLines: 3,
                maxLines: 6,
                focusToken: focusToken,
                onHeightChange: { updated in
                    if abs(editorHeight - updated) > 0.5 {
                        editorHeight = updated
                    }
                },
                onFocusChange: { focused in
                    isEditorFocused = focused
                },
                onSubmit: {
                    saveAndClose()
                },
                onCancel: onDismiss
            )
            .frame(height: editorHeight)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difElevated))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isEditorFocused ? Color.difAccent.opacity(0.6) : Color.difHairline,
                        lineWidth: isEditorFocused ? 1 : 0.8
                    )
            )

            HStack(spacing: 6) {
                Text(L("Enter save · Shift+Enter newline", "Enter 保存 · Shift+Enter 换行"))
                    .font(.ui(size: 9.5))
                    .foregroundStyle(Color.difText3)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button(L("Done", "确定")) {
                    saveAndClose()
                }
                .buttonStyle(.plain)
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(Color.difAccent)
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .liquidGlassControl(.accent, in: Capsule())
            }
        }
        .padding(11)
        .frame(width: 340)
        .onAppear {
            draftComment = citation.comment ?? ""
            focusToken &+= 1
        }
        .onChange(of: citation.id) { _, _ in
            draftComment = citation.comment ?? ""
        }
        .onChange(of: citation.comment) { _, updated in
            let next = updated ?? ""
            if draftComment != next {
                draftComment = next
            }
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
