import AppKit
import Foundation
import SwiftUI

private struct AlmaSnapshotRenderKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var almaIsSnapshotRender: Bool {
        get { self[AlmaSnapshotRenderKey.self] }
        set { self[AlmaSnapshotRenderKey.self] = newValue }
    }
}

/// High-DPI SwiftUI `ImageRenderer` & pasteboard utilities for copying conversations, Mermaid diagrams, and Markdown tables
/// as either raw source text or crisp PNG images.
@MainActor
enum AgentSnapshotClipboard {
    static let sessionReferencePasteboardType = NSPasteboard.PasteboardType("com.nanshanbei.DiffCode.session-reference.v1")
    static let composerTextPasteboardType = NSPasteboard.PasteboardType("com.nanshanbei.DiffCode.composer-text.v1")

    static func copyText(_ text: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    static func copySessionID(_ threadID: UUID, pasteboard: NSPasteboard = .general) {
        copyText(threadID.uuidString, pasteboard: pasteboard)
    }

    static func copySessionReference(_ reference: SessionReference, pasteboard: NSPasteboard = .general) {
        let item = NSPasteboardItem()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(reference) {
            item.setData(data, forType: sessionReferencePasteboardType)
        }
        let jsonString = SessionReferenceCodec.clipboardJSONString(for: reference)
        item.setString(jsonString, forType: .string)
        pasteboard.clearContents()
        if !pasteboard.writeObjects([item]) {
            pasteboard.setString(jsonString, forType: .string)
        }
    }

    static func copySessionMetadata(_ thread: AgentThreadRecord, pasteboard: NSPasteboard = .general) {
        copySessionReference(SessionReference(thread: thread), pasteboard: pasteboard)
    }

    @discardableResult
    static func copyReviewReportMetadata(
        _ conversation: AgentConversation,
        pasteboard: NSPasteboard = .general
    ) -> SessionReference {
        let reference = SessionReference(reviewConversation: conversation)
        copySessionReference(reference, pasteboard: pasteboard)
        return reference
    }

    /// Copies a user message together with its image/file attachments using a structured pasteboard flavor
    /// (modeled after t3code's multi-flavor clipboard pattern) alongside plain text and image fallbacks
    /// so pasting into any DiffCode session restores both text and all attachments.
    static func copyUserMessage(
        text: String,
        attachments: [ChatAttachment],
        pasteboard: NSPasteboard = .general
    ) {
        let plainText = ImageReferenceCodec.plainDisplayString(
            from: AssistantCitationCodec.plainDisplayString(
                from: SessionReferenceCodec.plainDisplayString(from: text)
            ),
            attachments: attachments
        )
        let hasInlineTokens = plainText != text

        guard !attachments.isEmpty || hasInlineTokens else {
            copyText(text, pasteboard: pasteboard)
            return
        }

        let trimmedPlain = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = AgentAttachmentImageStore.CopiedUserMessagePayload(
            text: text,
            attachments: attachments
        )
        let item = NSPasteboardItem()
        if !attachments.isEmpty, let payloadData = try? JSONEncoder().encode(payload) {
            item.setData(payloadData, forType: AgentAttachmentImageStore.userMessagePayloadPasteboardType)
        }
        if hasInlineTokens, let rawData = text.data(using: .utf8) {
            item.setData(rawData, forType: composerTextPasteboardType)
        }
        if !trimmedPlain.isEmpty {
            item.setString(plainText, forType: .string)
        } else if let firstImage = attachments.first(where: { $0.kind == .image }),
                  let path = firstImage.path,
                  let image = NSImage(contentsOfFile: path),
                  let tiff = image.tiffRepresentation {
            if let rep = NSBitmapImageRep(data: tiff),
               let pngData = rep.representation(using: .png, properties: [:]) {
                item.setData(pngData, forType: .png)
            }
            item.setData(tiff, forType: .tiff)
        }

        pasteboard.clearContents()
        if !pasteboard.writeObjects([item]), !trimmedPlain.isEmpty {
            pasteboard.setString(plainText, forType: .string)
        }
    }

    @discardableResult
    static func writeNSImage(_ image: NSImage, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        if let tiffData = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiffData),
           let pngData = rep.representation(using: .png, properties: [:]) {
            pasteboard.declareTypes([.png, .tiff], owner: nil)
            let okPNG = pasteboard.setData(pngData, forType: .png)
            _ = pasteboard.setData(tiffData, forType: .tiff)
            return okPNG
        }
        return pasteboard.writeObjects([image])
    }

    @discardableResult
    static func copyViewAsImage<Content: View>(
        _ content: Content,
        fixedWidth: CGFloat? = nil,
        padding: CGFloat = 16,
        cornerRadius: CGFloat = 12,
        colorScheme: ColorScheme? = nil,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let image = renderNSImage(
            content,
            fixedWidth: fixedWidth,
            padding: padding,
            cornerRadius: cornerRadius,
            colorScheme: colorScheme
        ) else {
            return false
        }
        return writeNSImage(image, to: pasteboard)
    }

    static func renderNSImage<Content: View>(
        _ content: Content,
        fixedWidth: CGFloat? = nil,
        padding: CGFloat = 16,
        cornerRadius: CGFloat = 12,
        colorScheme: ColorScheme? = nil
    ) -> NSImage? {
        let resolvedScheme = colorScheme ?? defaultAppearanceColorScheme()
        let contentMaxWidth = fixedWidth.map { max(120, $0 - padding * 2) }
        let framed = content
            .environment(\.almaMarkdownMaxWidth, contentMaxWidth)
            .padding(padding)
            .frame(width: fixedWidth, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.difWindow)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.difHairline, lineWidth: 1)
            )
            .environment(\.colorScheme, resolvedScheme)
            .environment(\.almaIsSnapshotRender, true)

        let renderer = ImageRenderer(content: framed)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2.0
        return renderer.nsImage
    }

    @discardableResult
    static func copyMermaidDiagramAsImage(
        _ diagram: MermaidDiagram,
        colorScheme: ColorScheme? = nil,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let mermaidStyle = MarkdownTypographyStyle.current().mermaidTextStyle
        let diagramSize = MermaidDiagramView.preferredContentSize(for: diagram, zoomScale: 1.0, textStyle: mermaidStyle)
        let card = VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text("mermaid · \(diagram.kindBadge)")
                    .font(.code(11, weight: .semibold))
                    .foregroundStyle(Color.difText2)
            }
            MermaidDiagramView(diagram: diagram, zoomScale: 1.0, textStyle: mermaidStyle)
                .frame(width: max(260, ceil(diagramSize.width)), height: max(80, ceil(diagramSize.height)))
        }
        return copyViewAsImage(
            card,
            fixedWidth: max(320, ceil(diagramSize.width) + 32),
            padding: 16,
            cornerRadius: 12,
            colorScheme: colorScheme,
            pasteboard: pasteboard
        )
    }

    @discardableResult
    static func copyTableAsImage(
        headers: [String],
        alignments: [MarkdownTableAlignment],
        rows: [[String]],
        repoRootPath: String?,
        fontSize: CGFloat = 13,
        colorScheme: ColorScheme? = nil,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let padding: CGFloat = 14
        let contentWidth = MarkdownTableColumnLayout.preferredSnapshotWidth(
            headers: headers,
            rows: rows,
            fontSize: fontSize
        )
        let columnWidths = MarkdownTableColumnLayout.resolveSnapshotColumnWidths(
            headers: headers,
            rows: rows,
            availableWidth: contentWidth,
            fontSize: fontSize
        )
        let grid = MarkdownTableGridContent(
            headers: headers,
            alignments: alignments,
            rows: rows,
            repoRootPath: repoRootPath,
            fontSize: fontSize,
            columnWidths: columnWidths
        )
        return copyViewAsImage(
            grid,
            fixedWidth: contentWidth + padding * 2,
            padding: padding,
            cornerRadius: 10,
            colorScheme: colorScheme,
            pasteboard: pasteboard
        )
    }

    private static func defaultAppearanceColorScheme() -> ColorScheme {
        let match = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .aqua ? .light : .dark
    }
}

/// Static non-scrolling user-message snapshot rendered cleanly into an exported PNG image.
struct AlmaUserBubbleSnapshotView: View {
    let turn: AgentTurnRecord

    var body: some View {
        let imageAttachments = turn.attachments.filter { $0.kind == .image }
        let fileAttachments = turn.attachments.filter { $0.kind != .image }

        VStack(alignment: .leading, spacing: 8) {
            if !imageAttachments.isEmpty {
                HStack(spacing: 6) {
                    ForEach(imageAttachments) { attachment in
                        if let path = attachment.path,
                           let image = AgentImageThumbnailCache.shared.cachedOrSynchronouslyDecodedThumbnail(for: path, maxPixel: 256) {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 96, height: 96)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }

            if !fileAttachments.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(fileAttachments) { file in
                        Text("@\(file.name)")
                            .font(.code(10.5))
                            .foregroundStyle(Color.difText2)
                    }
                }
            }

            if !turn.userMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(turn.userMessage)
                    .font(.ui(size: 13))
                    .foregroundStyle(Color.difText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.difSelection.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.difAccent.opacity(0.28), lineWidth: 0.75)
        )
    }
}

/// Static assistant Markdown snapshot view for copy-as-image.
struct AlmaAssistantReplySnapshotView: View {
    let markdown: String
    let repoRootPath: String?

    var body: some View {
        AlmaMarkdownView(markdown: markdown, repoRootPath: repoRootPath)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Combined Q&A turn snapshot view rendered into a Retina PNG image for sharing.
struct AlmaTurnSnapshotView: View {
    let userMessage: String
    let assistantMarkdown: String
    let turnNumber: Int
    let startedAt: Date
    let repoRootPath: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("#\(turnNumber)")
                    .font(.code(10.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difSelection.opacity(0.6)))
                Text(startedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.code(10))
                    .foregroundStyle(Color.difText3)
                Spacer()
            }

            if !userMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(userMessage)
                    .font(.ui(size: 13))
                    .foregroundStyle(Color.difText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.difSelection.opacity(0.68))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.difAccent.opacity(0.25), lineWidth: 0.75)
                    )
            }

            if !assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                AlmaMarkdownView(markdown: assistantMarkdown, repoRootPath: repoRootPath)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
