import AppKit
import Foundation
import OSLog
import SwiftUI
@preconcurrency import WebKit

private let webTimelineLogger = Logger(subsystem: "com.nanshanbei.DiffCode", category: "WebTimeline")

// MARK: - WebKit-Backed Long Agent Conversation Timeline Engine

/// Pure row model fed into `AlmaWebTimelineController` (incremental DOM patch per `rowKey` + `contentSignature`).
struct AlmaWebTimelineRow: Equatable {
    enum Kind {
        case earlierBanner(threadID: UUID, hiddenOlderCount: Int, totalTurns: Int, batchCount: Int)
        case turnHeader(turn: AgentTurnRecord, turnNumber: Int, handover: TurnHandoverInfo?, isHighlighted: Bool)
        case fallbackThinking(turnID: UUID, text: String, durationSeconds: TimeInterval?, isTurnActive: Bool, isTrailingLive: Bool, hasFormalReplyAfter: Bool)
        case block(turnID: UUID, block: AlmaFlatTurnBlock, isTurnActive: Bool, thinkingDurationSeconds: TimeInterval?, subagentActivities: [String: AlmaSubagentLiveActivity], isHighlighted: Bool)
        case panelFallbackThinking(turnID: UUID, text: String, durationSeconds: TimeInterval?, isTurnActive: Bool, isStreaming: Bool, hasSubsequentOperation: Bool)
        case panelProcessFold(turnID: UUID, fold: AlmaThreadTurnView.HistoricalProcessFoldResult, thinkingDurationSeconds: TimeInterval?, subagentActivities: [String: AlmaSubagentLiveActivity])
        case panelBlock(turnID: UUID, block: AlmaTimelineSegment.VisibleBlock, isTurnActive: Bool, thinkingDurationSeconds: TimeInterval?, keepExpandedIDs: Set<UUID>, followedItemIDs: Set<UUID>, subagentActivities: [String: AlmaSubagentLiveActivity], isHighlighted: Bool)
        case fallbackMarkdown(turnID: UUID, markdown: String, isTurnActive: Bool, isHighlighted: Bool)
        case panelRunningBar(turn: AgentTurnRecord, hasReplyContent: Bool, showsThinkingFallback: Bool, liveness: AgentRunLivenessSnapshot? = nil)
        case emptyWaiting(turnID: UUID)
        case failedError(turnID: UUID, message: String)
        case assistantFooter(turn: AgentTurnRecord, turnNumber: Int, hasReplyContent: Bool, showInlineTrace: Bool, isChangedFilesExpanded: Bool, canFork: Bool)
        case extractedSkillCard(turnID: UUID, record: ExtractedSkillRecord?, progress: SkillExtractionProgress?, projectRootPath: String?)
    }

    let rowKey: String
    let turnID: UUID
    let scrollUUID: UUID?
    let topSpacing: CGFloat
    let contentSignature: Int
    let kind: Kind

    static func == (lhs: AlmaWebTimelineRow, rhs: AlmaWebTimelineRow) -> Bool {
        lhs.rowKey == rhs.rowKey
            && lhs.turnID == rhs.turnID
            && lhs.scrollUUID == rhs.scrollUUID
            && lhs.topSpacing == rhs.topSpacing
            && lhs.contentSignature == rhs.contentSignature
    }
}

/// Geometry & theme snapshot bridged into `AlmaWebTimelineController`.
struct AlmaWebTimelineGeometry: Equatable {
    let viewportWidth: CGFloat
    let columnOriginX: CGFloat
    let contentWidth: CGFloat
    let topPadding: CGFloat
    let bottomSpacerHeight: CGFloat
    let scrollerBottomInset: CGFloat
    var modeMaxContentWidth: CGFloat = 0
    var fixedHorizontalPadding: CGFloat = -1
    var baseLeadingInset: CGFloat = 20
    var baseTrailingInset: CGFloat = 20
    var bottomInsetAnimationToken: Int = 0
    var bottomInsetAnimationDurationMs: Double = 0
}

// MARK: - Row-to-HTML Renderer

enum AlmaWebTimelineHTMLBuilder {
    private static func esc(_ s: String) -> String {
        AlmaWebMarkdownRenderer.escapeHTML(s)
    }

    private static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return str
    }

    private static func sfIcon(_ name: String, size: CGFloat = 12, extraClass: String = "", weight: String = "medium") -> String {
        let cls = extraClass.isEmpty ? "tl-svg" : "tl-svg \(extraClass)"
        let symClass = AlmaWebAssetSchemeHandler.symbolCSSClassName(name: name, weightName: weight)
        let sz = String(format: "%.1f", Double(size))
        return "<span class=\"\(cls) \(symClass)\" style=\"width:\(sz)px;height:\(sz)px;\" aria-hidden=\"true\"></span>"
    }

    private static func orbCanvas(mode: String, size: CGFloat, colorToken: String = "text", extraClass: String = "") -> String {
        let cls = extraClass.isEmpty ? "tl-orb-canvas" : "tl-orb-canvas \(extraClass)"
        let sz = String(format: "%.1f", Double(size))
        return "<canvas class=\"\(cls)\" data-orb-mode=\"\(esc(mode))\" data-orb-size=\"\(sz)\" data-orb-color=\"\(esc(colorToken))\" style=\"width:\(sz)px;height:\(sz)px;\"></canvas>"
    }

    private static func webOrbMode(for kind: AlmaActivityPhaseKind) -> String {
        switch kind {
        case .thinking: return "rubik"
        case .exploring: return "globe"
        case .making, .generic: return "web"
        case .running: return "orbits"
        }
    }

    @MainActor
    static func renderRowHTML(
        _ row: AlmaWebTimelineRow,
        repoRootPath: String?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        displayStyle: Settings.AgentTimelineDisplayStyle,
        contentWidth: CGFloat,
        mermaidTextStyle: MermaidTextStyle,
        rowStateStore: AlmaTimelineRowStateStore?,
        expandedChangedFilesAll: Bool
    ) -> String {
        switch row.kind {
        case let .earlierBanner(_, hiddenOlderCount, _, batchCount):
            let nextBatch = min(batchCount, hiddenOlderCount)
            let loadingLabel = esc(L("Loading…", "正在加载…"))
            let loadLabel = esc(L(
                "Load \(nextBatch) earlier turns (\(hiddenOlderCount) remaining)",
                "加载更早的 \(nextBatch) 轮（还有 \(hiddenOlderCount) 轮）"
            ))
            let allLabel = esc(L("Load all", "全部展开"))
            let allBtn = hiddenOlderCount > batchCount
                ? "<button type=\"button\" class=\"tl-pill-btn secondary\" data-tl-action=\"load-all\" data-label-default=\"\(allLabel)\" data-label-loading=\"\(loadingLabel)\"><span class=\"tl-btn-label\">\(allLabel)</span></button>"
                : ""
            return """
            <div class="tl-earlier-banner">
                <button type="button" class="tl-pill-btn" data-tl-action="load-earlier" data-label-default="\(loadLabel)" data-label-loading="\(loadingLabel)">
                    <span class="tl-icon">\(sfIcon("clock.arrow.circlepath", size: 11.5))</span>
                    <span class="tl-btn-label">\(loadLabel)</span>
                </button>
                \(allBtn)
            </div>
            """

        case let .turnHeader(turn, turnNumber, handover, isHighlighted):
            let handoverHTML = handover.map { renderHandoverDivider($0) } ?? ""
            let bubbleHTML = renderUserBubbleHTML(
                persistenceKey: row.rowKey,
                turnID: turn.id,
                text: turn.userMessage,
                fullPrompt: turn.fullPrompt,
                attachments: turn.attachments,
                timestamp: turn.startedAt,
                turnNumber: turnNumber,
                guestSenderName: turn.guestSenderName,
                repoRootPath: repoRootPath,
                contentWidth: contentWidth,
                mermaidTextStyle: mermaidTextStyle,
                rowStateStore: rowStateStore,
                isHighlighted: isHighlighted
            )
            return handoverHTML + bubbleHTML

        case let .fallbackThinking(turnID, text, durationSeconds, isTurnActive, isTrailingLive, hasFormalReplyAfter):
            let step = AlmaTimelineSegment.ActivityStep.thinking(
                itemID: turnID,
                text: text,
                durationSeconds: durationSeconds
            )
            return renderActivityClusterHTML(
                clusterID: "fallback-think-\(turnID.uuidString)",
                steps: [step],
                activeThinkingIDs: isTurnActive && !hasFormalReplyAfter ? [turnID] : [],
                isTurnActive: isTurnActive,
                isTrailingLive: isTrailingLive,
                hasFormalReplyAfter: hasFormalReplyAfter,
                repoRootPath: repoRootPath,
                fallbackThinkingDuration: durationSeconds,
                toolDisclosureMode: toolDisclosureMode,
                rowStateStore: rowStateStore
            )

        case let .block(turnID, block, isTurnActive, thinkingDurationSeconds, subagentActivities, isHighlighted):
            switch block {
            case let .activityCluster(id, steps, activeThinkingIDs, isTrailingLive, hasFormalReplyAfter):
                return renderActivityClusterHTML(
                    clusterID: id,
                    steps: steps,
                    activeThinkingIDs: activeThinkingIDs,
                    isTurnActive: isTurnActive,
                    isTrailingLive: isTrailingLive,
                    hasFormalReplyAfter: hasFormalReplyAfter,
                    repoRootPath: repoRootPath,
                    fallbackThinkingDuration: thinkingDurationSeconds,
                    toolDisclosureMode: toolDisclosureMode,
                    rowStateStore: rowStateStore
                )

            case let .markdown(_, text, isStreaming):
                let mdHTML = AlmaWebMarkdownRenderer.renderMarkdownHTML(
                    text,
                    repoRootPath: repoRootPath,
                    isStreaming: isStreaming,
                    mermaidAvailableWidth: contentWidth,
                    mermaidTextStyle: mermaidTextStyle
                )
                let hlClass = isHighlighted ? " tl-highlighted" : ""
                return "<div class=\"tl-md-wrap\(hlClass)\" data-turn-id=\"\(turnID.uuidString)\">\(mdHTML)</div>"

            case let .userSteer(itemID, text, fullPrompt, attachments, timestamp):
                return renderUserBubbleHTML(
                    persistenceKey: row.rowKey,
                    turnID: itemID,
                    text: text,
                    fullPrompt: fullPrompt,
                    attachments: attachments,
                    timestamp: timestamp,
                    turnNumber: nil,
                    repoRootPath: repoRootPath,
                    contentWidth: contentWidth,
                    mermaidTextStyle: mermaidTextStyle,
                    rowStateStore: rowStateStore,
                    isHighlighted: isHighlighted
                )

            case let .subagentGroup(_, entries):
                return renderSubagentGroupHTML(entries: entries, liveActivities: subagentActivities, displayStyle: displayStyle)

            case let .runtimeRequest(_, _, requestID, title, detail, questions, resolution):
                return renderRuntimeRequestHTML(
                    turnID: turnID,
                    requestID: requestID,
                    title: title,
                    detail: detail,
                    questions: questions,
                    resolution: resolution,
                    repoRootPath: repoRootPath,
                    rowStateStore: rowStateStore
                )

            case let .statusNote(_, text, isError):
                let shortened = AlmaPathFormatter.shortenPaths(in: text, repoRootPath: repoRootPath)
                let cls = isError ? "tl-status-note error" : "tl-status-note"
                let icon = sfIcon(isError ? "exclamationmark.triangle.fill" : "info.circle", size: 12)
                return "<div class=\"\(cls)\"><span class=\"tl-note-icon\">\(icon)</span><span class=\"tl-note-text\">\(esc(shortened))</span></div>"

            case let .error(_, message):
                return renderErrorBannerHTML(message)
            }

        case let .panelFallbackThinking(turnID, text, durationSeconds, isTurnActive, isStreaming, hasSubsequentOperation):
            return renderPanelThinkingHTML(
                thinkingID: "pthink-fallback-\(turnID.uuidString)",
                text: text,
                isStreaming: isStreaming,
                durationSeconds: durationSeconds,
                keepExpandedWhileActive: false,
                turnIsActive: isTurnActive,
                hasSubsequentOperation: hasSubsequentOperation,
                toolDisclosureMode: toolDisclosureMode,
                rowStateStore: rowStateStore
            )

        case let .panelProcessFold(turnID, fold, thinkingDurationSeconds, subagentActivities):
            return renderPanelProcessFoldHTML(
                turnID: turnID,
                fold: fold,
                repoRootPath: repoRootPath,
                fallbackThinkingDuration: thinkingDurationSeconds,
                toolDisclosureMode: toolDisclosureMode,
                contentWidth: contentWidth,
                mermaidTextStyle: mermaidTextStyle,
                subagentActivities: subagentActivities,
                rowStateStore: rowStateStore
            )

        case let .panelBlock(turnID, block, isTurnActive, thinkingDurationSeconds, keepExpandedIDs, followedItemIDs, subagentActivities, isHighlighted):
            return renderPanelVisibleBlockHTML(
                turnID: turnID,
                rowKey: row.rowKey,
                block: block,
                isTurnActive: isTurnActive,
                fallbackThinkingDuration: thinkingDurationSeconds,
                keepExpandedIDs: keepExpandedIDs,
                followedItemIDs: followedItemIDs,
                subagentActivities: subagentActivities,
                repoRootPath: repoRootPath,
                toolDisclosureMode: toolDisclosureMode,
                contentWidth: contentWidth,
                mermaidTextStyle: mermaidTextStyle,
                rowStateStore: rowStateStore,
                isHighlighted: isHighlighted
            )

        case let .fallbackMarkdown(turnID, markdown, isTurnActive, isHighlighted):
            let mdHTML = AlmaWebMarkdownRenderer.renderMarkdownHTML(
                markdown,
                repoRootPath: repoRootPath,
                isStreaming: isTurnActive,
                mermaidAvailableWidth: contentWidth,
                mermaidTextStyle: mermaidTextStyle
            )
            let hlClass = isHighlighted ? " tl-highlighted" : ""
            return "<div class=\"tl-md-wrap\(hlClass)\" data-turn-id=\"\(turnID.uuidString)\">\(mdHTML)</div>"

        case let .panelRunningBar(turn, hasReplyContent, showsThinkingFallback, liveness):
            return renderPanelRunningBarHTML(
                turn: turn,
                hasReplyContent: hasReplyContent,
                showsThinkingFallback: showsThinkingFallback,
                liveness: liveness
            )

        case .emptyWaiting:
            return """
            <div class="tl-waiting-row">
                \(orbCanvas(mode: "morph", size: 20, colorToken: "text"))
                <span class="tl-shimmer-text">\(esc(L("Analyzing…", "正在分析…")))</span>
            </div>
            """

        case let .failedError(_, message):
            return renderErrorBannerHTML(message)

        case let .assistantFooter(turn, turnNumber, hasReplyContent, showInlineTrace, isChangedFilesExpanded, canFork):
            return renderAssistantFooterHTML(
                turn: turn,
                turnNumber: turnNumber,
                hasReplyContent: hasReplyContent,
                showInlineTrace: showInlineTrace,
                isChangedFilesExpanded: isChangedFilesExpanded,
                canFork: canFork,
                showAllChangedFiles: expandedChangedFilesAll,
                availableWidth: contentWidth
            )

        case let .extractedSkillCard(turnID, record, progress, projectRootPath):
            return renderExtractedSkillCardHTML(
                turnID: turnID,
                record: record,
                progress: progress,
                projectRootPath: projectRootPath,
                contentWidth: contentWidth,
                mermaidTextStyle: mermaidTextStyle
            )
        }
    }

    // MARK: - Subcomponents

    private static func renderHandoverDivider(_ handover: TurnHandoverInfo) -> String {
        let titleText: String
        switch handover.kind {
        case .modelSwitch: titleText = L("Model switch", "切换模型")
        case .sessionRebuilt: titleText = L("Session handover", "会话交接")
        case .providerAndModelSwitch: titleText = L("Context handover", "会话交接")
        }
        let providerChanged = handover.fromProvider != nil
            && handover.toProvider != nil
            && handover.fromProvider != handover.toProvider
        let modelChanged = handover.fromModelID != handover.toModelID
            && (handover.fromModelID != nil || handover.toModelID != nil)
        let effortChanged = handover.fromReasoningEffort != handover.toReasoningEffort
            && (handover.fromReasoningEffort != nil || handover.toReasoningEffort != nil)
        func endpoint(provider: T3ProviderKind?, model: String?, effort: String?, includeEffort: Bool) -> String {
            var parts: [String] = []
            if providerChanged, let provider { parts.append(provider.displayName) }
            if let model, !model.isEmpty {
                parts.append(model)
            } else if !providerChanged, let provider {
                parts.append(provider.displayName)
            }
            if includeEffort, let effort, !effort.isEmpty { parts.append(effort) }
            return parts.joined(separator: " · ")
        }
        var detailText = ""
        if handover.kind == .modelSwitch && (modelChanged || providerChanged) {
            let from = endpoint(provider: handover.fromProvider, model: handover.fromModelID, effort: handover.fromReasoningEffort, includeEffort: effortChanged)
            let to = endpoint(provider: handover.toProvider, model: handover.toModelID, effort: handover.toReasoningEffort, includeEffort: effortChanged)
            if !from.isEmpty && !to.isEmpty { detailText = "\(from) → \(to)" }
        }
        if detailText.isEmpty {
            let to = endpoint(provider: handover.toProvider, model: handover.toModelID, effort: handover.toReasoningEffort, includeEffort: true)
            if !to.isEmpty { detailText = to }
        }
        let detailSpan = detailText.isEmpty ? "" : "<span class=\"tl-handover-detail\">\(esc(detailText))</span>"
        let handoverIcon = sfIcon(
            handover.reason == "fork"
                ? "arrow.branch"
                : (handover.kind == .sessionRebuilt ? "arrow.triangle.2.circlepath" : "arrow.left.arrow.right"),
            size: 11
        )
        return """
        <div class="tl-handover">
            <span class="tl-handover-line"></span>
            <span class="tl-handover-badge">\(handoverIcon) <strong>\(esc(titleText))</strong>\(detailSpan)</span>
            <span class="tl-handover-line"></span>
        </div>
        """
    }

    @MainActor
    private static func renderUserBubbleHTML(
        persistenceKey: String,
        turnID: UUID,
        text: String,
        fullPrompt: String?,
        attachments: [ChatAttachment],
        timestamp: Date,
        turnNumber: Int?,
        guestSenderName: String? = nil,
        repoRootPath: String? = nil,
        contentWidth: CGFloat,
        mermaidTextStyle: MermaidTextStyle = .default,
        rowStateStore: AlmaTimelineRowStateStore?,
        isHighlighted: Bool
    ) -> String {
        let imageAttachments = attachments.filter { $0.kind == .image }
        let fileAttachments = attachments.filter { $0.kind != .image }
        for img in imageAttachments {
            AlmaWebAssetRegistry.shared.registerAttachmentImage(
                id: img.id,
                data: nil,
                filePath: img.path,
                mimeType: img.mimeType
            )
        }

        let extracted = AlmaUserBubbleBlock.extractBubbleContent(
            from: text,
            fullPrompt: fullPrompt,
            hasAttachments: !attachments.isEmpty
        )
        let saved = rowStateStore?.userBubbleStatesByKey[persistenceKey]
        let isLongExpanded = saved?.isLongTextExpanded ?? false
        let showFull = saved?.showFullPrompt ?? false
        let maxBubbleW = min(640, max(120, contentWidth * 0.80))
        let fontSize = CGFloat(Settings.shared.markdownFontSize)
        let measureText = AlmaUserBubbleLayoutPolicy.displayMeasurementText(for: extracted.proseText)
        let isCollapsible = !extracted.proseText.isEmpty && AlmaUserBubbleLayoutPolicy.shouldCollapseLongText(
            measureText,
            maxBubbleWidth: maxBubbleW,
            fontSize: fontSize
        )

        var imagesHTML = ""
        if !imageAttachments.isEmpty {
            var thumbs = ""
            for img in imageAttachments {
                let src = AlmaWebAssetRegistry.attachmentURLString(for: img.id, maxPixelSize: 360)
                thumbs += "<button type=\"button\" class=\"tl-img-thumb-btn\" data-tl-action=\"preview-image\" data-turn-id=\"\(turnID.uuidString)\" data-att-id=\"\(img.id.uuidString)\"><img src=\"\(esc(src))\" alt=\"\(esc(img.name))\" decoding=\"async\"/></button>"
            }
            imagesHTML = "<div class=\"tl-img-gallery\">\(thumbs)</div>"
        }

        let normalizedGuestName = guestSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveGuestName = (normalizedGuestName?.isEmpty == false) ? normalizedGuestName : nil
        let guestBadgeHTML: String = {
            guard let name = effectiveGuestName else { return "" }
            let prefix = esc(L("Guest", "访客"))
            return "<div class=\"tl-guest-sender-badge\"><span class=\"tl-chip-icon\">\(sfIcon("person.wave.2.fill", size: 10))</span><span>\(prefix) · \(esc(name))</span></div>"
        }()

        var innerParts: [String] = []
        if !guestBadgeHTML.isEmpty {
            innerParts.append(guestBadgeHTML)
        }
        if !fileAttachments.isEmpty {
            var chips = ""
            for att in fileAttachments {
                let icon = sfIcon(att.kind == .pastedText ? "doc.on.clipboard" : "doc.text", size: 10.5)
                chips += "<span class=\"tl-file-chip\"><span class=\"tl-chip-icon\">\(icon)</span>\(esc(att.name))</span>"
            }
            innerParts.append("<div class=\"tl-chip-strip\">\(chips)</div>")
        }

        if !extracted.citations.isEmpty || !extracted.threadReferences.isEmpty {
            var refChips = ""
            for (idx, c) in extracted.citations.enumerated() {
                if let comment = c.trimmedComment {
                    let commentHTML = esc(comment).replacingOccurrences(of: "\n", with: "<br/>")
                    refChips += """
                    <button type="button" class="tl-ref-pill has-comment" data-tl-action="open-citation" data-turn-id="\(turnID.uuidString)" data-idx="\(idx)"><span class="tl-ref-quote-row"><span class="tl-chip-icon">\(sfIcon("quote.opening", size: 10))</span><span class="tl-ref-quote">\(esc(c.chipTitle))</span></span><span class="tl-ref-comment-row"><span class="tl-ref-comment-icon">\(sfIcon("text.bubble", size: 10))</span><span class="tl-ref-comment">\(commentHTML)</span></span></button>
                    """
                } else {
                    refChips += "<button type=\"button\" class=\"tl-ref-pill\" data-tl-action=\"open-citation\" data-turn-id=\"\(turnID.uuidString)\" data-idx=\"\(idx)\"><span class=\"tl-chip-icon\">\(sfIcon("quote.opening", size: 10))</span><span class=\"tl-ref-quote\">\(esc(c.chipTitle))</span></button>"
                }
            }
            for (idx, ref) in extracted.threadReferences.enumerated() {
                refChips += "<button type=\"button\" class=\"tl-ref-pill\" data-tl-action=\"open-thread-ref\" data-turn-id=\"\(turnID.uuidString)\" data-idx=\"\(idx)\"><span class=\"tl-chip-icon\">\(sfIcon("bubble.left.and.bubble.right", size: 10.5))</span>\(esc(ref.title))</button>"
            }
            innerParts.append("<div class=\"tl-chip-strip\">\(refChips)</div>")
        }

        for (idx, q) in extracted.quotedCodeBlocks.enumerated() {
            innerParts.append(renderQuotedCodeCard(q, turnID: turnID, index: idx))
        }

        let resolvedSegments: [AlmaUserBubbleBodySegment] = {
            if !extracted.bodySegments.isEmpty { return extracted.bodySegments }
            if !extracted.proseText.isEmpty { return [.text(extracted.proseText)] }
            return []
        }()
        if !resolvedSegments.isEmpty {
            var segHTML = ""
            var inlineCodeIdx = 0
            let bubbleInnerWidth = max(200, maxBubbleW - 30)
            for seg in resolvedSegments {
                switch seg {
                case .text(let chunk):
                    let collapsedCls = (isCollapsible && !isLongExpanded) ? " collapsed" : ""
                    let renderedBody = renderUserMarkdownWithInlinePills(
                        chunk,
                        turnID: turnID,
                        imageAttachments: imageAttachments,
                        repoRootPath: repoRootPath,
                        availableWidth: bubbleInnerWidth,
                        mermaidTextStyle: mermaidTextStyle
                    )
                    segHTML += "<div class=\"tl-user-text\(collapsedCls)\">\(renderedBody)</div>"
                case .codeBlock(let q):
                    segHTML += renderQuotedCodeCard(q, turnID: turnID, index: 1000 + inlineCodeIdx)
                    inlineCodeIdx += 1
                }
            }
            innerParts.append("<div class=\"tl-user-segments\">\(segHTML)</div>")
        }

        if isCollapsible {
            let moreLabel = esc(L("Show more", "展开全部"))
            let lessLabel = esc(L("Show less", "收起"))
            let label = isLongExpanded ? lessLabel : moreLabel
            let arrowCls = isLongExpanded ? "tl-arrow open" : "tl-arrow"
            innerParts.append("""
            <button type="button" class="tl-show-more-btn" data-tl-action="toggle-user-long" data-key="\(esc(persistenceKey))" data-label-more="\(moreLabel)" data-label-less="\(lessLabel)">
                <span>\(label)</span>\(sfIcon("chevron.down", size: 10, extraClass: arrowCls))
            </button>
            """)
        }

        let hasExpandablePrompt = (fullPrompt != nil && fullPrompt != text)
        if hasExpandablePrompt, let fullPrompt {
            let openCls = showFull ? " open" : ""
            innerParts.append("<div class=\"tl-prompt-collapse\(openCls)\" data-full-prompt=\"\(esc(persistenceKey))\"><div class=\"tl-collapse-inner\"><pre class=\"tl-full-prompt\">\(esc(fullPrompt))</pre></div></div>")
        }

        let hasBubbleBodyContent = innerParts.count > (guestBadgeHTML.isEmpty ? 0 : 1)
        let showBubble = hasBubbleBodyContent
        let standaloneGuestBadgeHTML = (!showBubble && !guestBadgeHTML.isEmpty) ? guestBadgeHTML : ""
        let bubbleClasses = [
            "tl-user-bubble",
            effectiveGuestName != nil ? "tl-guest-bubble" : nil,
            isHighlighted ? "tl-highlighted" : nil,
        ].compactMap { $0 }.joined(separator: " ")
        let bubbleDiv = showBubble
            ? "<div class=\"\(bubbleClasses)\" style=\"max-width:\(Int(maxBubbleW))px;\">\(innerParts.joined())</div>"
            : ""

        var footerBtns = ""
        if hasExpandablePrompt {
            footerBtns += "<button type=\"button\" class=\"tl-icon-btn\" data-tl-action=\"toggle-full-prompt\" data-key=\"\(esc(persistenceKey))\" title=\"\(esc(L("Show Full Context", "查看完整上下文")))\">\(sfIcon("text.alignleft", size: 11))</button>"
        }
        if !extracted.plainBody.isEmpty || !attachments.isEmpty {
            footerBtns += "<button type=\"button\" class=\"tl-icon-btn\" data-tl-action=\"copy-user\" data-turn-id=\"\(turnID.uuidString)\" title=\"\(esc(L("Copy message", "复制")))\">\(sfIcon("doc.on.doc", size: 11))</button>"
        }
        if turnNumber != nil {
            footerBtns += "<button type=\"button\" class=\"tl-icon-btn\" data-tl-action=\"user-rollback-menu\" data-turn-id=\"\(turnID.uuidString)\" title=\"\(esc(L("Rollback conversation or files…", "回滚会话或文件…")))\">\(sfIcon("arrow.uturn.backward", size: 11))</button>"
        }

        let timeStr = turnNumber.map { "#\($0) · \(formatClockTime(timestamp))" } ?? formatClockTime(timestamp)
        return """
        <div class="tl-user-wrap" data-turn-id="\(turnID.uuidString)" data-persistence-key="\(esc(persistenceKey))">
            \(standaloneGuestBadgeHTML)
            \(imagesHTML)
            \(bubbleDiv)
            <div class="tl-user-footer">
                <div class="tl-hover-tools">\(footerBtns)</div>
                <span class="tl-time-label" title="\(esc(formatFullDateTime(timestamp)))">\(esc(timeStr))</span>
            </div>
        </div>
        """
    }

    private static func renderQuotedCodeCard(_ q: AlmaUserQuotedCodeBlock, turnID: UUID, index: Int) -> String {
        let pathTitle = q.filePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? (q.effectiveLanguage ?? "code")
        let lineTag = q.lineLabel.map { "<span class=\"tl-quote-lines\">\(esc($0))</span>" } ?? ""
        let hl = AlmaWebMarkdownRenderer.renderHighlightedCodeSnippet(
            code: q.code,
            language: q.effectiveLanguage,
            filePath: q.filePath
        )
        let langClass = hl.isGo ? " lang-go" : ""
        return """
        <div class="tl-quoted-card\(langClass)">
            <button type="button" class="tl-quoted-hdr" data-tl-action="open-quoted-code" data-turn-id="\(turnID.uuidString)" data-idx="\(index)">
                <span class="tl-quoted-path">\(sfIcon("chevron.left.forwardslash.chevron.right", size: 10.5)) \(esc(pathTitle))</span>
                \(lineTag)
            </button>
            <pre class="tl-quoted-pre"><code>\(hl.html)</code></pre>
        </div>
        """
    }

    /// Renders user-sent prose as Markdown (with user-message safety rules: single-tilde literal,
    /// raw HTML escaped, written ordered list numbers kept, leading spaces preserved, single line breaks)
    /// while preserving inline session and image reference pills inside the formatted flow.
    private static func renderUserMarkdownWithInlinePills(
        _ raw: String,
        turnID: UUID,
        imageAttachments: [ChatAttachment],
        repoRootPath: String?,
        availableWidth: CGFloat,
        mermaidTextStyle: MermaidTextStyle
    ) -> String {
        var pillMap: [String: AlmaWebMarkdownRenderer.InlineTokenReplacement] = [:]
        var nextPillID = 0
        var tokenized = ""
        tokenized.reserveCapacity(raw.count)

        for seg in SessionReferenceCodec.parseSegments(from: raw) {
            switch seg {
            case .text(let chunk):
                for imgSeg in ImageReferenceCodec.parseSegments(from: chunk) {
                    switch imgSeg {
                    case .text(let plain):
                        tokenized += plain
                    case .image(let imgRef):
                        let resolvedIdx = ImageReferenceCodec.displayIndex(
                            for: imgRef.attachmentID,
                            fallbackIndex: imgRef.index,
                            in: imageAttachments
                        )
                        let label = (resolvedIdx ?? imgRef.index).map { "#\($0)" }
                            ?? (imgRef.name.isEmpty ? "Image" : imgRef.name)
                        let attAttr = " data-tl-action=\"preview-image\" data-turn-id=\"\(turnID.uuidString)\" data-att-id=\"\(imgRef.attachmentID.uuidString)\""
                        let pillHTML = "<button type=\"button\" class=\"tl-img-ref-pill\"\(attAttr)>\(sfIcon("photo.fill", size: 10.5, weight: "semibold"))<span>\(esc(label))</span></button>"
                        let token = "\u{E022}PILL\(nextPillID)\u{E023}"
                        nextPillID += 1
                        pillMap[token] = AlmaWebMarkdownRenderer.InlineTokenReplacement(html: pillHTML, plainText: label)
                        tokenized += token
                    }
                }
            case .session(let ref):
                let title = ref.title.isEmpty ? ref.id.uuidString : ref.title
                let pillHTML = "<button type=\"button\" class=\"tl-session-pill\" data-tl-action=\"open-session-ref\" data-session-id=\"\(ref.id.uuidString)\">\(sfIcon("bubble.left.and.bubble.right", size: 10.5)) \(esc(title))</button>"
                let token = "\u{E022}PILL\(nextPillID)\u{E023}"
                nextPillID += 1
                pillMap[token] = AlmaWebMarkdownRenderer.InlineTokenReplacement(html: pillHTML, plainText: title)
                tokenized += token
            }
        }

        let rendered = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            tokenized,
            repoRootPath: repoRootPath,
            isStreaming: false,
            mermaidAvailableWidth: availableWidth,
            mermaidTextStyle: mermaidTextStyle,
            options: .userMessage,
            inlineTokenReplacements: pillMap
        )
        return rendered.isEmpty ? esc(raw) : rendered
    }

    // MARK: - Activity Cluster (Thinking + Tools + Permissions)

    @MainActor
    private static func renderActivityClusterHTML(
        clusterID: String,
        steps: [AlmaTimelineSegment.ActivityStep],
        activeThinkingIDs: Set<UUID>,
        isTurnActive: Bool,
        isTrailingLive: Bool,
        hasFormalReplyAfter: Bool,
        repoRootPath: String?,
        fallbackThinkingDuration: TimeInterval?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        rowStateStore: AlmaTimelineRowStateStore?
    ) -> String {
        let phaseList = AlmaFlatActivityPhase.cachedGroup(steps: steps, streamingThinkingIDs: activeThinkingIDs)
        guard !phaseList.isEmpty else { return "" }

        let hasRunningStep = steps.contains { step in
            switch step {
            case .toolCall(let e): return e.isRunning
            case .thinking(let id, _, _): return activeThinkingIDs.contains(id)
            case .permissionDecision: return false
            }
        }
        let isLive = isTurnActive && (hasRunningStep || isTrailingLive)
        let isIdleAfterLastPhase = isLive && !hasRunningStep && isTrailingLive
        let shouldHoldExpanded = isTurnActive && !hasFormalReplyAfter
        let isOnlyThinking = phaseList.allSatisfy { $0.kind == .thinking }
        let keepOpenBySetting = (toolDisclosureMode == .expanded) || (toolDisclosureMode == .minimal && isOnlyThinking)

        let saved = rowStateStore?.activityStatesByClusterID[clusterID]
        let defaultExpanded: Bool = {
            if let saved {
                return saved.showTimelineView || saved.selectedPhaseIndex != nil || (shouldHoldExpanded && !saved.userCollapsedDuringHold)
            }
            return shouldHoldExpanded || (isLive && !isIdleAfterLastPhase) || keepOpenBySetting
        }()

        let overflowCount = max(0, phaseList.count - 8)
        let lastIndex = phaseList.count - 1
        var badgesHTML = ""
        if overflowCount > 0 {
            badgesHTML += "<button type=\"button\" class=\"tl-phase-overflow\" data-tl-action=\"toggle-activity\" data-cluster-id=\"\(esc(clusterID))\">+\(overflowCount)</button>"
        }
        for (localIdx, phase) in phaseList.dropFirst(overflowCount).enumerated() {
            let realIdx = overflowCount + localIdx
            let isAlive = isLive && realIdx == lastIndex && !isIdleAfterLastPhase
            let isSelected = (saved?.selectedPhaseIndex == realIdx) || isAlive
            let cls = "tl-phase-badge\(isSelected ? " selected" : "")\(isAlive ? " alive" : "")"
            badgesHTML += "<button type=\"button\" class=\"\(cls)\" data-tl-action=\"select-phase\" data-cluster-id=\"\(esc(clusterID))\" data-phase-idx=\"\(realIdx)\">\(phaseGlyph(phase.kind))</button>"
        }

        let headerLabelHTML: String
        if isLive, let activePhase = phaseList.last, !isIdleAfterLastPhase {
            let copy = activePhase.headerCopy(isLive: true, fallbackThinkingDuration: fallbackThinkingDuration)
            let txt = copy.rest.isEmpty ? copy.verb : "\(copy.verb) \(copy.rest)"
            headerLabelHTML = """
            <div class="tl-activity-live-hdr">
                \(orbCanvas(mode: webOrbMode(for: activePhase.kind), size: 17, colorToken: "text"))
                <span class="tl-shimmer-text">\(esc(txt))</span>
            </div>
            """
        } else {
            let totalTools = steps.reduce(0) { if case .toolCall = $1 { return $0 + 1 }; return $0 }
            let totalPerms = steps.reduce(0) { if case .permissionDecision = $1 { return $0 + 1 }; return $0 }
            let summary = activitySummaryText(
                phaseList: phaseList,
                isOnlyThinking: isOnlyThinking,
                totalTools: totalTools,
                totalPermissions: totalPerms,
                fallbackThinkingDuration: fallbackThinkingDuration
            )
            headerLabelHTML = """
            <button type="button" class="tl-activity-summary-btn" data-tl-action="toggle-activity" data-cluster-id="\(esc(clusterID))">
                <span>\(summary)</span>
                \(sfIcon("chevron.down", size: 10.5, extraClass: "tl-chevron"))
            </button>
            """
        }

        var timelineBodyHTML = ""
        for (idx, phase) in phaseList.enumerated() {
            let phaseIsActive = isLive && idx == lastIndex && hasRunningStep
            let selectedPhaseIdx = saved?.selectedPhaseIndex
            let hiddenPhase = (selectedPhaseIdx != nil && selectedPhaseIdx != idx && !isLive) ? " hidden" : ""
            var phaseHTML = ""
            if phase.kind == .thinking && !isOnlyThinking && !phaseIsActive {
                let copy = phase.headerCopy(isLive: false, fallbackThinkingDuration: fallbackThinkingDuration)
                phaseHTML += "<div class=\"tl-phase-subhdr\"><strong>\(esc(copy.verb))</strong> \(esc(copy.rest))</div>"
            }
            if phase.kind == .thinking {
                let combined = phase.steps.compactMap { step -> String? in
                    if case .thinking(_, let t, _) = step {
                        let norm = AlmaThinkingBlockView.normalizedDisplayText(t)
                        return norm.isEmpty ? nil : norm
                    }
                    return nil
                }.joined(separator: "\n\n")
                if !combined.isEmpty {
                    let barCls = phaseIsActive ? "tl-think-block live" : "tl-think-block"
                    let thinkDots = phaseIsActive
                        ? "<div class=\"tl-think-live-badge\">\(orbCanvas(mode: "rubik", size: 14, colorToken: "text"))</div>"
                        : ""
                    let thinkKey = "\(clusterID)-p\(idx)"
                    let thinkContent: String = phaseIsActive
                        ? "<span class=\"tl-think-visible\"></span>"
                        : esc(combined).replacingOccurrences(of: "\n", with: "<br/>")
                    let rawAttr = phaseIsActive ? " data-raw-text=\"\(esc(combined))\"" : ""
                    phaseHTML += "<div class=\"\(barCls)\">\(thinkDots)<div class=\"tl-think-body\" data-think-key=\"\(esc(thinkKey))\" data-streaming=\"\(phaseIsActive ? "1" : "0")\"\(rawAttr)>\(thinkContent)</div></div>"
                }
            } else {
                for step in phase.steps {
                    switch step {
                    case .thinking(let itemID, let text, _):
                        let norm = AlmaThinkingBlockView.normalizedDisplayText(text)
                        if !norm.isEmpty {
                            let stepLive = phaseIsActive && activeThinkingIDs.contains(itemID)
                            let thinkDots = stepLive
                                ? "<div class=\"tl-think-live-badge\">\(orbCanvas(mode: "rubik", size: 14, colorToken: "text"))</div>"
                                : ""
                            let thinkKey = "\(clusterID)-\(itemID.uuidString)"
                            let thinkContent: String = stepLive
                                ? "<span class=\"tl-think-visible\"></span>"
                                : esc(norm).replacingOccurrences(of: "\n", with: "<br/>")
                            let rawAttr = stepLive ? " data-raw-text=\"\(esc(norm))\"" : ""
                            phaseHTML += "<div class=\"tl-think-block\(stepLive ? " live" : "")\">\(thinkDots)<div class=\"tl-think-body\" data-think-key=\"\(esc(thinkKey))\" data-streaming=\"\(stepLive ? "1" : "0")\"\(rawAttr)>\(thinkContent)</div></div>"
                        }
                    case .toolCall(let entry):
                        let rowID = "\(clusterID)-\(entry.id)"
                        let pres = AlmaToolRowPresentation.build(from: entry, repoRootPath: repoRootPath)
                        let hasPayload = !(entry.displayInput ?? "").isEmpty || !(entry.displayOutput ?? "").isEmpty
                        let toggled = saved?.toggledToolIDs[entry.id]
                        let defaultOpen: Bool = switch toolDisclosureMode {
                        case .minimal:
                            false
                        case .collapsed:
                            !entry.isFileReadWriteTool && entry.isRunning && isTurnActive
                        case .expanded:
                            true
                        }
                        let isOpen = toggled ?? defaultOpen
                        phaseHTML += renderToolRowHTML(
                            clusterID: clusterID,
                            rowID: rowID,
                            toolID: entry.id,
                            entry: entry,
                            pres: pres,
                            hasPayload: hasPayload,
                            isOpen: isOpen,
                            repoRootPath: repoRootPath
                        )
                    case let .permissionDecision(_, requestID, title, detail, questions, resolution):
                        phaseHTML += renderRuntimeRequestHTML(
                            turnID: UUID(),
                            requestID: requestID,
                            title: title,
                            detail: detail,
                            questions: questions,
                            resolution: resolution,
                            repoRootPath: repoRootPath,
                            rowStateStore: rowStateStore
                        )
                    }
                }
            }
            timelineBodyHTML += "<div class=\"tl-phase-group\" data-phase-idx=\"\(idx)\"\(hiddenPhase)>\(phaseHTML)</div>"
        }

        let idleRow = (isLive && isIdleAfterLastPhase)
            ? "<div class=\"tl-waiting-row compact\">\(orbCanvas(mode: "orbits", size: 20, colorToken: "text"))<span class=\"tl-shimmer-text\">\(esc(L("Following the thread", "正在跟进…")))</span></div>"
            : ""

        let openClass = defaultExpanded ? " open" : ""
        let liveAttr = isLive ? "1" : "0"
        return """
        <div class="tl-activity-cluster\(openClass)" data-cluster-id="\(esc(clusterID))" data-is-live="\(liveAttr)">
            <div class="tl-activity-hdr">
                <div class="tl-phase-stack">\(badgesHTML)</div>
                \(headerLabelHTML)
            </div>
            <div class="tl-activity-body">
                <div class="tl-collapse-inner">
                    <div class="tl-activity-rail">\(timelineBodyHTML)</div>
                </div>
            </div>
            \(idleRow)
        </div>
        """
    }

    private static func phaseGlyph(_ kind: AlmaActivityPhaseKind) -> String {
        switch kind {
        case .thinking: return sfIcon("brain", size: 12.5, weight: "semibold")
        case .exploring: return sfIcon("magnifyingglass", size: 12, weight: "semibold")
        case .making: return sfIcon("pencil.line", size: 12, weight: "semibold")
        case .running: return sfIcon("terminal", size: 12, weight: "semibold")
        case .generic: return sfIcon("wrench.and.screwdriver", size: 12, weight: "semibold")
        }
    }

    private static func activitySummaryText(
        phaseList: [AlmaFlatActivityPhase],
        isOnlyThinking: Bool,
        totalTools: Int,
        totalPermissions: Int,
        fallbackThinkingDuration: TimeInterval?
    ) -> String {
        if isOnlyThinking {
            let totalSec = phaseList.reduce(0.0) { $0 + $1.thinkingSeconds }
            let resolvedSec = totalSec > 0 ? totalSec : (fallbackThinkingDuration ?? 0)
            if resolvedSec >= 0.5 {
                let sec = max(1, Int(resolvedSec.rounded()))
                return "<strong>\(esc(L("Thought", "已思考")))</strong> <span class=\"muted\">\(esc(L("for \(sec)s", "\(sec) 秒")))</span>"
            }
            return "<strong>\(esc(L("Thought", "已思考")))</strong>"
        }
        if totalTools > 0 && totalPermissions > 0 {
            let t = totalTools == 1 ? L("Used 1 tool", "使用了 1 个工具") : L("Used \(totalTools) tools", "使用了 \(totalTools) 个工具")
            let p = totalPermissions == 1 ? L("1 approval", "1 项审批") : L("\(totalPermissions) approvals", "\(totalPermissions) 项审批")
            return "<strong>\(esc("\(t) · \(p)"))</strong>"
        }
        if totalTools > 0 {
            let t = totalTools == 1 ? L("Used 1 tool", "使用了 1 个工具") : L("Used \(totalTools) tools", "使用了 \(totalTools) 个工具")
            return "<strong>\(esc(t))</strong>"
        }
        if totalPermissions > 0 {
            let p = totalPermissions == 1 ? L("Handled 1 approval", "已处理 1 项审批") : L("Handled \(totalPermissions) approvals", "已处理 \(totalPermissions) 项审批")
            return "<strong>\(esc(p))</strong>"
        }
        return "<strong>\(esc(L("Completed activity", "已完成处理")))</strong>"
    }

    private static func renderToolRowHTML(
        clusterID: String,
        rowID: String,
        toolID: String,
        entry: AlmaTimelineSegment.ToolCallEntry,
        pres: AlmaToolRowPresentation,
        hasPayload: Bool,
        isOpen: Bool,
        repoRootPath: String?
    ) -> String {
        let statusDot: String
        if pres.isRunning {
            statusDot = "<span class=\"tl-tool-dot running\"></span>"
        } else if pres.isError {
            statusDot = "<span class=\"tl-tool-dot error\">\(sfIcon("exclamationmark.circle.fill", size: 11.5))</span>"
        } else {
            statusDot = ""
        }
        var diffPills = ""
        if let plus = pres.plusLines, plus > 0 {
            diffPills += "<span class=\"tl-diff-plus\">+\(plus)</span>"
        }
        if let minus = pres.minusLines, minus > 0 {
            diffPills += "<span class=\"tl-diff-minus\">-\(minus)</span>"
        }

        var payloadHTML = ""
        if hasPayload {
            let inText = entry.displayInput.flatMap { $0.isEmpty ? nil : AlmaPathFormatter.shortenPaths(in: $0, repoRootPath: repoRootPath) }
            let outText = entry.displayOutput.flatMap { $0.isEmpty ? nil : AlmaPathFormatter.shortenPaths(in: $0, repoRootPath: repoRootPath) }
            var sections = ""
            if let inText {
                sections += "<div class=\"tl-tool-sec-lbl\">\(esc(L("Input", "输入")))</div><pre class=\"tl-tool-pre\">\(esc(inText))</pre>"
            }
            if let outText {
                let errCls = pres.isError ? " error" : ""
                sections += "<div class=\"tl-tool-sec-lbl\">\(esc(L("Output", "输出")))</div><pre class=\"tl-tool-pre\(errCls)\">\(esc(outText))</pre>"
            }
            payloadHTML = """
            <div class="tl-tool-collapse">
                <div class="tl-collapse-inner">
                    <div class="tl-tool-well">\(sections)</div>
                </div>
            </div>
            """
        }

        let openCls = (isOpen && hasPayload) ? " open" : ""
        let runningCls = pres.isRunning ? " running" : ""
        let clickableCls = hasPayload ? " clickable" : ""
        let chevronHTML = hasPayload ? sfIcon("chevron.down", size: 10, extraClass: "tl-tool-chevron") : ""
        return """
        <div class="tl-tool-row\(openCls)\(runningCls)" data-tool-row-id="\(esc(rowID))" data-cluster-id="\(esc(clusterID))" data-tool-id="\(esc(toolID))">
            <button type="button" class="tl-tool-hdr\(clickableCls)" data-tl-action="toggle-tool">
                \(statusDot)
                <span class="tl-tool-verb">\(esc(pres.verb))</span>
                \(pres.object.isEmpty ? "" : "<span class=\"tl-tool-obj\">\(esc(pres.object))</span>")
                \(diffPills)
                \(chevronHTML)
            </button>
            \(payloadHTML)
        </div>
        """
    }

    // MARK: - Subagents, Runtime Requests, Errors & Footer

    private static func renderSubagentGroupHTML(
        entries: [AlmaTimelineSegment.SubagentEntry],
        liveActivities: [String: AlmaSubagentLiveActivity],
        displayStyle: Settings.AgentTimelineDisplayStyle
    ) -> String {
        if entries.count == 1, let entry = entries.first {
            return renderSingleSubagentCard(
                entry,
                live: liveActivities[entry.subagentID] ?? .resolve(status: entry.status, childThread: nil),
                isEmbeddedInGroup: false,
                displayStyle: displayStyle
            )
        }
        let liveCount = entries.filter(\.status.isActive).count
        let settledCount = entries.filter(\.status.isTerminal).count
        let title = L("\(entries.count) Subagents · \(settledCount)/\(entries.count) completed", "\(entries.count) 个 Subagent 会话 · 已完成 \(settledCount)/\(entries.count)")
        let hint = liveCount > 0 ? L("Running \(liveCount)", "运行中 \(liveCount)") : L("Click to preview", "点击预览详情")
        var cards = ""
        for entry in entries {
            cards += renderSingleSubagentCard(
                entry,
                live: liveActivities[entry.subagentID] ?? .resolve(status: entry.status, childThread: nil),
                isEmbeddedInGroup: true,
                displayStyle: displayStyle
            )
        }
        let hdrIcon = liveCount > 0
            ? orbCanvas(mode: "orbits", size: 14, colorToken: "indigo")
            : sfIcon("point.3.connected.trianglepath.dotted", size: 12)
        return """
        <div class="tl-subagent-group\(liveCount > 0 ? " running" : "")">
            <div class="tl-subagent-group-hdr">
                <span class="tl-subagent-group-title" style="color:var(--dif-indigo);display:inline-flex;align-items:center;gap:6px;">\(hdrIcon) <span style="color:var(--dif-text);">\(esc(title))</span></span>
                <span class="tl-subagent-group-hint">\(esc(hint))</span>
            </div>
            <div class="tl-subagent-group-list">\(cards)</div>
        </div>
        """
    }

    private static func renderSingleSubagentCard(
        _ entry: AlmaTimelineSegment.SubagentEntry,
        live: AlmaSubagentLiveActivity,
        isEmbeddedInGroup: Bool = false,
        displayStyle: Settings.AgentTimelineDisplayStyle = .text
    ) -> String {
        let statusColor: String
        let statusLabel: String
        switch entry.status {
        case .pending, .running:
            statusColor = "var(--dif-indigo)"
            statusLabel = live.compactLabel
        case .waiting:
            statusColor = "var(--dif-orange)"
            statusLabel = L("Waiting", "等待中")
        case .completed:
            statusColor = "var(--dif-added)"
            statusLabel = L("Completed", "已完成")
        case .failed:
            statusColor = "var(--dif-removed)"
            statusLabel = L("Failed", "失败")
        case .cancelled:
            statusColor = "var(--dif-text3)"
            statusLabel = L("Cancelled", "已取消")
        }
        var badges = ""
        if let role = entry.role?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty, role != entry.title {
            badges += "<span class=\"tl-sub-badge indigo\">\(esc(role))</span>"
        } else if let agentType = entry.agentType?.trimmingCharacters(in: .whitespacesAndNewlines), !agentType.isEmpty, agentType != entry.title {
            badges += "<span class=\"tl-sub-badge indigo\">\(esc(agentType))</span>"
        }
        if let model = entry.modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            badges += "<span class=\"tl-sub-badge accent\">\(esc(model))</span>"
        }
        var stats = ""
        if let tokens = entry.usage?.totalTokens ?? entry.usage?.effectiveUsedContextTokens, tokens > 0 {
            stats += "<span class=\"tl-sub-stat\">\(esc(formatTokenCount(tokens)))</span>"
        }
        if let ms = entry.durationMs ?? entry.usage?.durationMs {
            stats += "<span class=\"tl-sub-stat\">\(esc(formatDurationMs(ms)))</span>"
        }

        let isPanelStyle = displayStyle == .panels
        let rawSnippet: String? = (entry.status == .failed ? entry.errorMessage : nil) ?? entry.resultText ?? entry.prompt
        let snippetHTML: String
        if let clipped = boundedSubagentSnippet(from: rawSnippet, maxChars: 280) {
            if isPanelStyle {
                let failCls = entry.status == .failed ? " error" : ""
                snippetHTML = """
                <button type="button" class="tl-p-sub-snippet\(failCls)" data-tl-action="preview-subagent-result" data-subagent-id="\(esc(entry.subagentID))">
                    <span class="tl-p-sub-snippet-txt">\(esc(clipped))</span>
                    <span class="tl-p-sub-snippet-icon">\(sfIcon("doc.text.magnifyingglass", size: 10.5, weight: "semibold"))</span>
                </button>
                """
            } else {
                snippetHTML = "<button type=\"button\" class=\"tl-sub-snippet\" data-tl-action=\"preview-subagent-result\" data-subagent-id=\"\(esc(entry.subagentID))\">\(esc(clipped))</button>"
            }
        } else {
            snippetHTML = ""
        }

        let cardIconHTML: String
        switch entry.status {
        case .pending, .running:
            let subOrbMode: String = switch live {
            case .starting: "orbits"
            case .thinking: "rubik"
            case .responding: "morph"
            case .tool(let sym, _, _):
                if sym == "globe" || sym == "magnifyingglass" || sym == "doc.text" {
                    "globe"
                } else if sym == "pencil.line" {
                    "web"
                } else {
                    "orbits"
                }
            case .waiting: "morph"
            }
            cardIconHTML = orbCanvas(mode: subOrbMode, size: 13, colorToken: "indigo")
        case .waiting:
            cardIconHTML = "<span style=\"color:var(--dif-orange);display:inline-flex;\">\(sfIcon("clock.fill", size: 12))</span>"
        case .completed:
            cardIconHTML = "<span style=\"color:var(--dif-added);display:inline-flex;\">\(sfIcon("checkmark.circle.fill", size: 12))</span>"
        case .failed:
            cardIconHTML = "<span style=\"color:var(--dif-removed);display:inline-flex;\">\(sfIcon("exclamationmark.triangle.fill", size: 12))</span>"
        case .cancelled:
            cardIconHTML = "<span style=\"color:var(--dif-text3);display:inline-flex;\">\(sfIcon("slash.circle", size: 12))</span>"
        }

        let cardClasses = "tl-subagent-card"
            + (isEmbeddedInGroup ? " embedded" : " standalone")
            + (entry.status.isActive ? " running" : "")
        let statusTrailingHTML: String
        if isPanelStyle {
            statusTrailingHTML = """
            <span class="tl-p-sub-pill" style="color:\(statusColor);background:color-mix(in srgb, \(statusColor) 14%, transparent);">\(esc(statusLabel))</span>
            <span class="tl-p-sub-preview">\(esc(L("Preview", "预览"))) \(sfIcon("chevron.right", size: 9.5, weight: "bold"))</span>
            """
        } else {
            statusTrailingHTML = "<span class=\"tl-sub-status\" style=\"color:\(statusColor);display:inline-flex;align-items:center;gap:3px;\">\(esc(statusLabel)) \(sfIcon("chevron.right", size: 9.5))</span>"
        }
        return """
        <div class="\(cardClasses)" data-subagent-id="\(esc(entry.subagentID))">
            <button type="button" class="tl-sub-hdr" data-tl-action="preview-subagent-session" data-subagent-id="\(esc(entry.subagentID))">
                \(cardIconHTML)
                <span class="tl-sub-title">\(esc(entry.title))</span>
                \(badges)
                <span class="tl-spacer"></span>
                \(stats)
                \(statusTrailingHTML)
            </button>
            \(snippetHTML)
        </div>
        """
    }

    /// Extracts at most `maxChars` whitespace-collapsed preview characters in O(maxChars) without scanning huge outputs.
    static func boundedSubagentSnippet(from raw: String?, maxChars: Int = 280) -> String? {
        guard let raw, !raw.isEmpty, maxChars > 0 else { return nil }
        var out = ""
        out.reserveCapacity(min(raw.count, maxChars + 2))
        var lastWasSpace = true
        var count = 0
        for ch in raw {
            if ch.isWhitespace || ch.isNewline {
                if !lastWasSpace {
                    if count >= maxChars {
                        out.append("…")
                        return out
                    }
                    out.append(" ")
                    lastWasSpace = true
                    count += 1
                }
            } else {
                if count >= maxChars {
                    if lastWasSpace, out.last == " " {
                        out.removeLast()
                    }
                    out.append("…")
                    return out
                }
                out.append(ch)
                lastWasSpace = false
                count += 1
            }
        }
        if lastWasSpace, out.last == " " {
            out.removeLast()
        }
        return out.isEmpty ? nil : out
    }

    private static func decisionBadgeLabel(_ decision: RuntimeRequestDecision?) -> String {
        switch decision {
        case .allowOnce: return L("Allowed once", "已允许本次")
        case .allowAlways: return L("Always allowed", "始终允许")
        case .denyOnce, .denyAlways: return L("Denied", "已拒绝")
        case .submitAnswers: return L("Submitted", "已提交")
        case .cancel: return L("Cancelled", "已取消")
        case nil: return L("Decided", "已处理")
        }
    }

    struct ResolvedRuntimeRequestAnswerRow: Equatable, Sendable {
        var label: String
        var questionText: String?
        var answerText: String
    }

    static func resolvedRuntimeRequestAnswerRows(
        questions: [UserInputQuestion],
        resolution: RuntimeRequestResolution
    ) -> [ResolvedRuntimeRequestAnswerRow] {
        guard !resolution.answers.isEmpty else { return [] }
        var rows: [ResolvedRuntimeRequestAnswerRow] = []
        var consumedKeys = Set<String>()
        let companionIDs = Set(questions.compactMap(\.companionOtherFieldID))

        for question in questions {
            if companionIDs.contains(question.id) {
                consumedKeys.insert(question.id)
                continue
            }
            var combined: [String] = []
            var seen = Set<String>()
            let appendClean: ([String]?) -> Void = { list in
                guard let list else { return }
                for raw in list {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if seen.insert(trimmed).inserted {
                        combined.append(trimmed)
                    }
                }
            }

            if resolution.answers[question.id] != nil {
                consumedKeys.insert(question.id)
                appendClean(resolution.answers[question.id])
            }
            if let compID = question.companionOtherFieldID {
                consumedKeys.insert(compID)
                appendClean(resolution.answers[compID])
            }
            guard !combined.isEmpty else { continue }

            let answerText: String
            if question.isSecret {
                answerText = "••••••"
            } else {
                var rendered: [String] = []
                var seenRendered = Set<String>()
                for raw in combined {
                    let label = (question.options.first(where: { $0.id == raw })?.label ?? raw)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty else { continue }
                    if seenRendered.insert(label).inserted {
                        rendered.append(label)
                    }
                }
                guard !rendered.isEmpty else { continue }
                answerText = rendered.joined(separator: ", ")
            }
            let trimmedHeader = question.header?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedQuestion = question.question.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedHeader.isEmpty {
                let subQuestion = (!trimmedQuestion.isEmpty && trimmedQuestion != trimmedHeader) ? trimmedQuestion : nil
                rows.append(ResolvedRuntimeRequestAnswerRow(
                    label: trimmedHeader,
                    questionText: subQuestion,
                    answerText: answerText
                ))
            } else {
                rows.append(ResolvedRuntimeRequestAnswerRow(
                    label: trimmedQuestion.isEmpty ? question.id : trimmedQuestion,
                    questionText: nil,
                    answerText: answerText
                ))
            }
        }

        for key in resolution.answers.keys.sorted() where !consumedKeys.contains(key) {
            guard let rawValues = resolution.answers[key] else { continue }
            var cleaned: [String] = []
            var seen = Set<String>()
            for raw in rawValues {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if seen.insert(trimmed).inserted {
                    cleaned.append(trimmed)
                }
            }
            guard !cleaned.isEmpty else { continue }
            rows.append(ResolvedRuntimeRequestAnswerRow(
                label: key,
                questionText: nil,
                answerText: cleaned.joined(separator: ", ")
            ))
        }
        return rows
    }

    private static func resolvedDecisionPresentation(
        decision: RuntimeRequestDecision,
        hasQuestions: Bool
    ) -> (iconName: String, iconColor: String, badgeClass: String) {
        switch decision {
        case .allowOnce, .allowAlways, .submitAnswers:
            return (
                hasQuestions ? "questionmark.bubble.fill" : "checkmark.shield.fill",
                "var(--dif-added)",
                "ok"
            )
        case .denyOnce, .denyAlways:
            return ("hand.raised.slash.fill", "var(--dif-removed)", "danger")
        case .cancel:
            return ("hand.raised", "var(--dif-text3)", "muted")
        }
    }

    @MainActor
    static func renderRuntimeRequestHTML(
        turnID: UUID,
        requestID: String,
        title: String,
        detail: String?,
        questions: [UserInputQuestion],
        resolution: RuntimeRequestResolution?,
        repoRootPath: String?,
        rowStateStore: AlmaTimelineRowStateStore? = nil
    ) -> String {
        if resolution == nil && !questions.isEmpty {
            return """
            <div class="tl-status-note">
                <span class="tl-note-icon" style="color:var(--dif-accent)">\(sfIcon("questionmark.bubble.fill", size: 12.5))</span>
                <span>\(esc(L("Waiting for your selection in the interactive prompt below…", "请在下方弹出的选择卡片中作答…")))</span>
            </div>
            """
        }
        let shortTitle = AlmaPathFormatter.shortenPaths(in: title, repoRootPath: repoRootPath)
        let shortDetail = detail.flatMap { $0.isEmpty ? nil : AlmaPathFormatter.shortenPaths(in: $0, repoRootPath: repoRootPath) }
        if let resolution {
            let decision = decisionBadgeLabel(resolution.decision)
            let answerRows = resolvedRuntimeRequestAnswerRows(questions: questions, resolution: resolution)
            let presentation = resolvedDecisionPresentation(
                decision: resolution.decision,
                hasQuestions: !questions.isEmpty || !answerRows.isEmpty
            )
            let hasExpandableContent = !answerRows.isEmpty || shortDetail != nil
            if hasExpandableContent {
                let isOpen = rowStateStore?.runtimeRequestExpandedByID[requestID] ?? false
                let openCls = isOpen ? " open" : ""
                let detailHTML = shortDetail.map { "<div class=\"tl-req-detail\">\(esc($0))</div>" } ?? ""
                let answersHTML: String
                if answerRows.isEmpty {
                    answersHTML = ""
                } else {
                    let itemsHTML = answerRows.map { row in
                        let subQ = row.questionText.map { "<div class=\"tl-req-q-sub\">\(esc($0))</div>" } ?? ""
                        return """
                        <div class="tl-req-qa">
                            <div class="tl-req-q">\(esc(row.label))</div>
                            \(subQ)
                            <div class="tl-req-a">\(esc(row.answerText))</div>
                        </div>
                        """
                    }.joined()
                    answersHTML = "<div class=\"tl-req-answers\">\(itemsHTML)</div>"
                }
                return """
                <div class="tl-req-card resolved expandable\(openCls)" data-request-id="\(esc(requestID))">
                    <button type="button" class="tl-req-hdr tl-req-toggle" data-tl-action="toggle-runtime-request" data-request-id="\(esc(requestID))">
                        <span class="tl-req-title" style="display:inline-flex;align-items:center;gap:6px;"><span style="color:\(presentation.iconColor);display:inline-flex;">\(sfIcon(presentation.iconName, size: 13, weight: "semibold"))</span> \(esc(shortTitle))</span>
                        <span class="tl-req-hdr-right">
                            <span class="tl-req-badge \(presentation.badgeClass)">\(esc(decision))</span>
                            \(sfIcon("chevron.right", size: 9.5, extraClass: "tl-req-chevron", weight: "bold"))
                        </span>
                    </button>
                    <div class="tl-req-collapse">
                        <div class="tl-collapse-inner">
                            <div class="tl-req-body">
                                \(detailHTML)
                                \(answersHTML)
                            </div>
                        </div>
                    </div>
                </div>
                """
            }
            return """
            <div class="tl-req-card resolved">
                <div class="tl-req-hdr">
                    <span class="tl-req-title" style="display:inline-flex;align-items:center;gap:6px;"><span style="color:\(presentation.iconColor);display:inline-flex;">\(sfIcon(presentation.iconName, size: 13, weight: "semibold"))</span> \(esc(shortTitle))</span>
                    <span class="tl-req-badge \(presentation.badgeClass)">\(esc(decision))</span>
                </div>
            </div>
            """
        }
        return """
        <div class="tl-req-card pending" data-turn-id="\(turnID.uuidString)" data-request-id="\(esc(requestID))">
            <div class="tl-req-hdr">
                <span class="tl-req-title" style="display:inline-flex;align-items:center;gap:6px;"><span style="color:var(--dif-orange);display:inline-flex;">\(sfIcon("hand.raised.fill", size: 13))</span> \(esc(shortTitle))</span>
                <span class="tl-req-badge warn">\(esc(L("Action Required", "需要确认")))</span>
            </div>
            \(shortDetail.map { "<div class=\"tl-req-detail\">\(esc($0))</div>" } ?? "")
            <div class="tl-req-actions">
                <button type="button" class="tl-req-btn primary" data-tl-action="resolve-request" data-decision="allowOnce">\(esc(L("Allow Once", "允许本次")))</button>
                <button type="button" class="tl-req-btn" data-tl-action="resolve-request" data-decision="allowAlways">\(esc(L("Allow Always", "始终允许")))</button>
                <button type="button" class="tl-req-btn danger" data-tl-action="resolve-request" data-decision="denyOnce">\(esc(L("Deny", "拒绝")))</button>
            </div>
        </div>
        """
    }

    private static func renderExtractedSkillCardHTML(
        turnID: UUID,
        record: ExtractedSkillRecord?,
        progress: SkillExtractionProgress?,
        projectRootPath: String?,
        contentWidth: CGFloat,
        mermaidTextStyle: MermaidTextStyle
    ) -> String {
        if let progress,
           progress.stage == .analyzing || progress.stage == .extracting || progress.stage == .saving {
            let iconName = progress.stage == .saving ? "square.and.arrow.down" : "sparkles"
            return """
            <div class="tl-skill-card progress" data-turn-id="\(turnID.uuidString)">
                <div class="tl-skill-progress-row">
                    <span class="tl-skill-icon accent">\(sfIcon(iconName, size: 12.5))</span>
                    <span class="tl-skill-progress-text">\(esc(progress.message))</span>
                </div>
            </div>
            """
        }

        guard let record, record.status != .dismissed else {
            return ""
        }

        let isSaved = record.status == .saved
        let statusClass = isSaved ? "saved" : "suggested"
        let headerIcon = isSaved ? "checkmark.seal.fill" : "sparkles"
        let headerTitle: String = {
            if isSaved {
                return record.action == .updated
                    ? L("Skill Updated", "已更新技能")
                    : L("Skill Saved", "已保存技能")
            }
            return record.action == .updated
                ? L("Suggested Skill Update", "建议更新技能")
                : L("Suggested Skill", "建议提取技能")
        }()

        let actionBadge = record.action == .updated
            ? L("Update", "更新")
            : L("New", "新建")

        var decideBadgeHTML = ""
        if record.stage1UsedDecisionsProtocol {
            let confText: String
            if let conf = record.stage1Confidence {
                confText = "Decide \(Int((conf * 100).rounded()))%"
            } else {
                confText = "Decide"
            }
            decideBadgeHTML = "<span class=\"tl-skill-badge decide\">\(esc(confText))</span>"
        }

        let effectiveProjectRoot = record.projectRootPath ?? projectRootPath
        let relPath = SkillExtractionService.displayPath(
            for: record.skillFilePath,
            projectRootPath: effectiveProjectRoot
        )
        let isProjectTarget = SkillExtractionService.isPathInsideProject(
            record.skillFilePath,
            projectRootPath: effectiveProjectRoot
        )

        let previewToggleLabel = esc(L("Preview SKILL.md", "预览 SKILL.md"))
        let previewHideLabel = esc(L("Hide Preview", "收起预览"))
        let saveButtonLabel: String = {
            if record.action == .updated {
                return L("Update Skill", "确认更新")
            }
            if isProjectTarget {
                return L("Save to Project", "保存到项目")
            }
            return L("Save to Global", "保存到全局")
        }()

        let actionsHTML: String
        if isSaved {
            actionsHTML = """
            <div class="tl-skill-actions">
                <button type="button" class="tl-skill-btn secondary" data-tl-action="toggle-skill-preview" data-label-show="\(previewToggleLabel)" data-label-hide="\(previewHideLabel)">
                    <span class="tl-skill-preview-label">\(previewToggleLabel)</span>
                </button>
                <button type="button" class="tl-skill-btn secondary" data-tl-action="skill-reveal" data-path="\(esc(record.skillFilePath))">
                    <span>\(esc(L("Reveal in Finder", "在 Finder 中显示")))</span>
                </button>
            </div>
            """
        } else {
            actionsHTML = """
            <div class="tl-skill-actions">
                <button type="button" class="tl-skill-btn primary" data-tl-action="skill-save" data-turn-id="\(turnID.uuidString)">
                    <span>\(esc(saveButtonLabel))</span>
                </button>
                <button type="button" class="tl-skill-btn secondary" data-tl-action="toggle-skill-preview" data-label-show="\(previewToggleLabel)" data-label-hide="\(previewHideLabel)">
                    <span class="tl-skill-preview-label">\(previewToggleLabel)</span>
                </button>
                <button type="button" class="tl-skill-btn ghost" data-tl-action="skill-dismiss" data-turn-id="\(turnID.uuidString)">
                    <span>\(esc(L("Dismiss", "忽略")))</span>
                </button>
            </div>
            """
        }

        let parsedSkill = SkillRegistry.parseFrontmatter(from: record.content)
        let frontmatterText = parsedSkill.rawFrontmatter
        let markdownBody = parsedSkill.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let frontmatterHTML: String = {
            guard let frontmatterText, !frontmatterText.isEmpty else { return "" }
            return """
            <details class="tl-skill-fm">
                <summary class="tl-skill-fm-summary">\(esc(L("Frontmatter", "元数据")))</summary>
                <pre class="tl-skill-pre"><code>\(esc(frontmatterText))</code></pre>
            </details>
            """
        }()
        let previewBodyHTML: String = {
            if !markdownBody.isEmpty {
                let rendered = AlmaWebMarkdownRenderer.renderMarkdownHTML(
                    markdownBody,
                    repoRootPath: effectiveProjectRoot,
                    isStreaming: false,
                    mermaidAvailableWidth: max(220, contentWidth - 48),
                    mermaidTextStyle: mermaidTextStyle
                )
                return "<div class=\"tl-skill-md\">\(rendered)</div>"
            }
            if !frontmatterHTML.isEmpty {
                return ""
            }
            return "<pre class=\"tl-skill-pre\"><code>\(esc(record.content))</code></pre>"
        }()

        return """
        <div class="tl-skill-card \(statusClass)" data-turn-id="\(turnID.uuidString)">
            <div class="tl-skill-hdr">
                <div class="tl-skill-hdr-left">
                    <span class="tl-skill-icon \(statusClass)">\(sfIcon(headerIcon, size: 12.5))</span>
                    <span class="tl-skill-title">\(esc(headerTitle))</span>
                    <code class="tl-skill-name">/\(esc(record.name))</code>
                    <span class="tl-skill-badge">\(esc(actionBadge))</span>
                    \(decideBadgeHTML)
                </div>
            </div>
            <div class="tl-skill-desc">\(esc(record.description))</div>
            <div class="tl-skill-path">\(esc(relPath))</div>
            <div class="tl-skill-preview" hidden>
                \(frontmatterHTML)
                \(previewBodyHTML)
            </div>
            \(actionsHTML)
        </div>
        """
    }

    private static func renderErrorBannerHTML(_ message: String) -> String {
        """
        <div class="tl-error-banner">
            <span class="tl-error-icon">\(sfIcon("exclamationmark.triangle.fill", size: 13))</span>
            <span class="tl-error-text">\(esc(message))</span>
        </div>
        """
    }

    @MainActor
    private static func renderAssistantFooterHTML(
        turn: AgentTurnRecord,
        turnNumber: Int,
        hasReplyContent: Bool,
        showInlineTrace: Bool,
        isChangedFilesExpanded: Bool,
        canFork: Bool,
        showAllChangedFiles: Bool,
        availableWidth: CGFloat
    ) -> String {
        let _ = turnNumber
        let totalAdd = turn.changedFiles.reduce(0) { $0 + $1.additions }
        let totalDel = turn.changedFiles.reduce(0) { $0 + $1.deletions }
        let worked = AlmaFlatTurnView.workedDurationLabel(for: turn)

        var leftItems = ""
        if let worked {
            leftItems += "<span class=\"tl-worked-lbl\" style=\"display:inline-flex;align-items:center;gap:4px;\">\(sfIcon("clock", size: 11)) \(esc(L("Worked for \(worked)", "耗时 \(worked)")))</span>"
        }
        if !turn.changedFiles.isEmpty {
            let fileLabel = L("\(turn.changedFiles.count) files", "\(turn.changedFiles.count) 个文件")
            let addTag = totalAdd > 0 ? "<span class=\"tl-diff-plus\">+\(totalAdd)</span>" : ""
            let delTag = totalDel > 0 ? "<span class=\"tl-diff-minus\">-\(totalDel)</span>" : ""
            let arrowCls = isChangedFilesExpanded ? "tl-arrow open" : "tl-arrow"
            leftItems += """
            <button type="button" class="tl-files-pill" data-tl-action="toggle-changed-files" data-turn-id="\(turn.id.uuidString)">
                <span style="color:var(--dif-added);display:inline-flex;">\(sfIcon("doc.badge.gearshape", size: 11.5))</span>
                <span>\(esc(fileLabel))</span>
                \(addTag)\(delTag)
                \(sfIcon("chevron.right", size: 9, extraClass: arrowCls))
            </button>
            """
        }

        var hoverBtns = ""
        if hasReplyContent {
            hoverBtns += "<button type=\"button\" class=\"tl-footer-btn\" data-tl-action=\"copy-reply-menu\" data-turn-id=\"\(turn.id.uuidString)\">\(sfIcon("doc.on.doc", size: 11)) <span>\(esc(L("Copy", "复制")))</span></button>"
            hoverBtns += "<button type=\"button\" class=\"tl-footer-btn\" data-tl-action=\"quote-reply\" data-turn-id=\"\(turn.id.uuidString)\">\(sfIcon("quote.bubble", size: 11)) <span>\(esc(L("Quote", "引用")))</span></button>"
            hoverBtns += "<button type=\"button\" class=\"tl-footer-btn accent\" data-tl-action=\"sidechat-reply\" data-turn-id=\"\(turn.id.uuidString)\">\(sfIcon("bubble.left.and.bubble.right", size: 11)) <span>\(esc(L("Side Chat", "旁聊")))</span></button>"
        }
        if canFork && turn.status == .completed {
            hoverBtns += "<button type=\"button\" class=\"tl-footer-btn\" data-tl-action=\"fork-turn\" data-turn-id=\"\(turn.id.uuidString)\" title=\"\(esc(L("Fork from this response", "从此处分叉")))\" aria-label=\"\(esc(L("Fork from this response", "从此处分叉")))\">\(sfIcon("arrow.branch", size: 11)) <span>\(esc(L("Fork", "分叉")))</span></button>"
        }
        if showInlineTrace, turn.trace != nil {
            hoverBtns += "<button type=\"button\" class=\"tl-footer-btn\" data-tl-action=\"show-trace\" data-turn-id=\"\(turn.id.uuidString)\">\(sfIcon("info.circle", size: 11.5))</button>"
        }

        var filesGridHTML = ""
        if !turn.changedFiles.isEmpty {
            let visibleLimit = AlmaFlatTurnView.changedFilesThreeRowLimit(
                files: turn.changedFiles,
                availableWidth: availableWidth,
                scale: UI.scale
            )
            let hasOverflow = visibleLimit < turn.changedFiles.count
            let displayed = (hasOverflow && !showAllChangedFiles) ? Array(turn.changedFiles.prefix(visibleLimit)) : turn.changedFiles
            let hiddenCount = max(0, turn.changedFiles.count - visibleLimit)
            var chips = ""
            for file in displayed {
                let name = URL(fileURLWithPath: file.path).lastPathComponent
                let status = file.statusCode.uppercased()
                let statusCls: String = switch status {
                case "A": "added"
                case "D": "deleted"
                case "R": "renamed"
                default: "modified"
                }
                let add = file.additions > 0 ? "<span class=\"tl-diff-plus\">+\(file.additions)</span>" : ""
                let del = file.deletions > 0 ? "<span class=\"tl-diff-minus\">-\(file.deletions)</span>" : ""
                chips += """
                <button type="button" class="tl-changed-chip \(statusCls)" data-tl-action="open-changed-file" data-turn-id="\(turn.id.uuidString)" data-path="\(esc(file.path))" title="\(esc(file.path))">
                    <span class="tl-file-status \(statusCls)">\(esc(status))</span>
                    <span class="tl-file-name">\(esc(name))</span>
                    \(add)\(del)
                </button>
                """
            }
            var moreBtn = ""
            if hasOverflow {
                let label = showAllChangedFiles
                    ? L("Collapse to 3 rows", "收起为前 3 行")
                    : (hiddenCount == 1 ? L("Show 1 more file", "展开其余 1 个文件") : L("Show \(hiddenCount) more files", "展开其余 \(hiddenCount) 个文件"))
                moreBtn = "<button type=\"button\" class=\"tl-show-more-files\" data-tl-action=\"toggle-changed-files-all\" data-turn-id=\"\(turn.id.uuidString)\">\(sfIcon(showAllChangedFiles ? "chevron.up" : "chevron.down", size: 10)) <span>\(esc(label))</span></button>"
            }
            filesGridHTML = "<div class=\"tl-files-collapse\"><div class=\"tl-collapse-inner\"><div class=\"tl-changed-grid-wrap\"><div class=\"tl-changed-grid\">\(chips)</div>\(moreBtn)</div></div></div>"
        }

        let openCls = (!turn.changedFiles.isEmpty && isChangedFilesExpanded) ? " open" : ""
        return """
        <div class="tl-assistant-footer\(openCls)" data-turn-id="\(turn.id.uuidString)">
            <div class="tl-footer-bar">
                \(leftItems)
                <div class="tl-footer-actions">\(hoverBtns)</div>
            </div>
            \(filesGridHTML)
        </div>
        """
    }

    // MARK: - Panel-Formatted Mode Renderers (perf-fix-and-optimize style)

    @MainActor
    private static func renderPanelProcessFoldHTML(
        turnID: UUID,
        fold: AlmaThreadTurnView.HistoricalProcessFoldResult,
        repoRootPath: String?,
        fallbackThinkingDuration: TimeInterval?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        contentWidth: CGFloat,
        mermaidTextStyle: MermaidTextStyle,
        subagentActivities: [String: AlmaSubagentLiveActivity],
        rowStateStore: AlmaTimelineRowStateStore?
    ) -> String {
        let foldID = "pfold-\(turnID.uuidString)"
        let isOpen = rowStateStore?.panelActivityExpandedByID[foldID] ?? false
        let toolSuffix = fold.toolCount > 0
            ? L(" · \(fold.toolCount) tools", " · \(fold.toolCount) 次工具")
            : ""
        let openLabel = L(
            "Hide earlier steps (\(fold.foldedSegments.count) blocks\(toolSuffix))",
            "收起前置过程（\(fold.foldedSegments.count) 段\(toolSuffix)）"
        )
        let closedLabel = L(
            "Earlier work (\(fold.foldedSegments.count) blocks\(toolSuffix))",
            "查看前置执行过程（\(fold.foldedSegments.count) 段\(toolSuffix)）"
        )
        let summary = isOpen ? openLabel : closedLabel
        var bodyHTML = ""
        for seg in fold.foldedSegments {
            bodyHTML += renderPanelSegmentHTML(
                turnID: turnID,
                segment: seg,
                isTurnActive: false,
                fallbackThinkingDuration: fallbackThinkingDuration,
                keepExpandedWhileActive: false,
                hasSubsequentOperation: true,
                subagentActivities: subagentActivities,
                repoRootPath: repoRootPath,
                toolDisclosureMode: toolDisclosureMode,
                contentWidth: contentWidth,
                mermaidTextStyle: mermaidTextStyle,
                rowStateStore: rowStateStore,
                isHighlighted: false
            )
        }
        let openCls = isOpen ? " open" : ""
        return """
        <div class="tl-p-panel tl-p-fold\(openCls)" data-panel-activity-id="\(esc(foldID))">
            <button type="button" class="tl-p-hdr" data-tl-action="toggle-panel-activity" data-panel-id="\(esc(foldID))" data-label-open="\(esc(openLabel))" data-label-closed="\(esc(closedLabel))">
                <span class="tl-p-fold-icon">\(sfIcon("clock.arrow.trianglehead.counterclockwise.rotate.90", size: 11, weight: "semibold"))</span>
                <span class="tl-p-summary">\(esc(summary))</span>
                \(sfIcon("chevron.right", size: 9.5, extraClass: "tl-p-chevron", weight: "bold"))
            </button>
            <div class="tl-p-collapse">
                <div class="tl-collapse-inner">
                    <div class="tl-p-body">\(bodyHTML)</div>
                </div>
            </div>
        </div>
        """
    }

    @MainActor
    private static func renderPanelVisibleBlockHTML(
        turnID: UUID,
        rowKey: String,
        block: AlmaTimelineSegment.VisibleBlock,
        isTurnActive: Bool,
        fallbackThinkingDuration: TimeInterval?,
        keepExpandedIDs: Set<UUID>,
        followedItemIDs: Set<UUID>,
        subagentActivities: [String: AlmaSubagentLiveActivity],
        repoRootPath: String?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        contentWidth: CGFloat,
        mermaidTextStyle: MermaidTextStyle,
        rowStateStore: AlmaTimelineRowStateStore?,
        isHighlighted: Bool
    ) -> String {
        switch block {
        case let .activeToolPanel(id, entries):
            return renderPanelActiveToolPanelHTML(
                panelID: id,
                entries: entries,
                repoRootPath: repoRootPath,
                toolDisclosureMode: toolDisclosureMode,
                rowStateStore: rowStateStore
            )
        case .segment(let segment):
            let firstItemID = segment.underlyingItemIDs.first
            let keepExpanded = firstItemID.map { keepExpandedIDs.contains($0) } ?? false
            let hasSubsequent = firstItemID.map { followedItemIDs.contains($0) } ?? !isTurnActive
            let _ = rowKey
            return renderPanelSegmentHTML(
                turnID: turnID,
                segment: segment,
                isTurnActive: isTurnActive,
                fallbackThinkingDuration: fallbackThinkingDuration,
                keepExpandedWhileActive: keepExpanded,
                hasSubsequentOperation: hasSubsequent,
                subagentActivities: subagentActivities,
                repoRootPath: repoRootPath,
                toolDisclosureMode: toolDisclosureMode,
                contentWidth: contentWidth,
                mermaidTextStyle: mermaidTextStyle,
                rowStateStore: rowStateStore,
                isHighlighted: isHighlighted
            )
        }
    }

    @MainActor
    private static func renderPanelSegmentHTML(
        turnID: UUID,
        segment: AlmaTimelineSegment,
        isTurnActive: Bool,
        fallbackThinkingDuration: TimeInterval?,
        keepExpandedWhileActive: Bool,
        hasSubsequentOperation: Bool,
        subagentActivities: [String: AlmaSubagentLiveActivity],
        repoRootPath: String?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        contentWidth: CGFloat,
        mermaidTextStyle: MermaidTextStyle,
        rowStateStore: AlmaTimelineRowStateStore?,
        isHighlighted: Bool
    ) -> String {
        switch segment {
        case let .activityGroup(id, steps):
            return renderPanelActivityGroupHTML(
                groupID: id,
                steps: steps,
                repoRootPath: repoRootPath,
                fallbackThinkingDuration: fallbackThinkingDuration,
                toolDisclosureMode: toolDisclosureMode,
                rowStateStore: rowStateStore
            )

        case let .toolGroup(id, entries):
            return renderPanelToolGroupHTML(
                groupID: id,
                entries: entries,
                repoRootPath: repoRootPath,
                toolDisclosureMode: toolDisclosureMode,
                rowStateStore: rowStateStore
            )

        case let .subagentGroup(_, entries):
            return renderSubagentGroupHTML(
                entries: entries,
                liveActivities: subagentActivities,
                displayStyle: .panels
            )

        case .item(let item):
            switch item.kind {
            case let .thinking(text, isStreaming, durationSeconds):
                return renderPanelThinkingHTML(
                    thinkingID: "pthink-\(item.id.uuidString)",
                    text: text,
                    isStreaming: isStreaming,
                    durationSeconds: durationSeconds ?? fallbackThinkingDuration,
                    keepExpandedWhileActive: keepExpandedWhileActive,
                    turnIsActive: isTurnActive,
                    hasSubsequentOperation: hasSubsequentOperation,
                    toolDisclosureMode: toolDisclosureMode,
                    rowStateStore: rowStateStore
                )

            case let .toolCall(callID, title, kind, input, output, status, segmentKey, durationMs):
                let entry = AlmaTimelineSegment.ToolCallEntry(
                    itemID: item.id,
                    callID: callID,
                    title: title,
                    kind: kind,
                    input: input,
                    output: output,
                    status: status,
                    segmentKey: segmentKey,
                    durationMs: durationMs,
                    createdAt: item.createdAt
                )
                return renderPanelActiveToolPanelHTML(
                    panelID: "ptool-single-\(item.id.uuidString)",
                    entries: [entry],
                    repoRootPath: repoRootPath,
                    toolDisclosureMode: toolDisclosureMode,
                    rowStateStore: rowStateStore
                )

            case let .markdown(text):
                let mdHTML = AlmaWebMarkdownRenderer.renderMarkdownHTML(
                    text,
                    repoRootPath: repoRootPath,
                    isStreaming: isTurnActive && !hasSubsequentOperation,
                    mermaidAvailableWidth: contentWidth,
                    mermaidTextStyle: mermaidTextStyle
                )
                let hlClass = isHighlighted ? " tl-highlighted" : ""
                return "<div class=\"tl-md-wrap\(hlClass)\" data-turn-id=\"\(turnID.uuidString)\">\(mdHTML)</div>"

            case let .userSteerMessage(text, fullPrompt, attachments, timestamp):
                return renderUserBubbleHTML(
                    persistenceKey: "steer-\(item.id.uuidString)",
                    turnID: item.id,
                    text: text,
                    fullPrompt: fullPrompt,
                    attachments: attachments,
                    timestamp: timestamp,
                    turnNumber: nil,
                    contentWidth: contentWidth,
                    rowStateStore: rowStateStore,
                    isHighlighted: isHighlighted
                )

            case let .runtimeRequest(requestID, title, detail, questions, resolution):
                return renderRuntimeRequestHTML(
                    turnID: turnID,
                    requestID: requestID,
                    title: title,
                    detail: detail,
                    questions: questions,
                    resolution: resolution,
                    repoRootPath: repoRootPath,
                    rowStateStore: rowStateStore
                )

            case let .statusNote(text, isError):
                let shortened = AlmaPathFormatter.shortenPaths(in: text, repoRootPath: repoRootPath)
                let cls = isError ? "tl-status-note error" : "tl-status-note"
                let icon = sfIcon(isError ? "exclamationmark.triangle.fill" : "info.circle", size: 12)
                return "<div class=\"\(cls)\"><span class=\"tl-note-icon\">\(icon)</span><span class=\"tl-note-text\">\(esc(shortened))</span></div>"

            case let .error(message):
                return renderErrorBannerHTML(message)

            case .subagent(let id, let title, let role, let agentType, let modelID, let status, let prompt, let resultText, let errorMessage, let childThreadID, let childSessionID, let usage, let durationMs):
                let entry = AlmaTimelineSegment.SubagentEntry(
                    itemID: item.id,
                    subagentID: id,
                    title: title,
                    role: role,
                    agentType: agentType,
                    modelID: modelID,
                    status: status,
                    prompt: prompt,
                    resultText: resultText,
                    errorMessage: errorMessage,
                    childThreadID: childThreadID,
                    childSessionID: childSessionID,
                    usage: usage,
                    durationMs: durationMs
                )
                return renderSubagentGroupHTML(
                    entries: [entry],
                    liveActivities: subagentActivities,
                    displayStyle: .panels
                )
            }
        }
    }

    private static func panelStepBadgeSpec(for step: AlmaTimelineSegment.ActivityStep) -> (symbol: String, tintCSS: String) {
        switch step {
        case .thinking:
            return ("brain", "var(--dif-accent)")
        case .toolCall(let entry):
            let sym = almaToolSymbol(kind: entry.displayKind, title: entry.displayTitle)
            if entry.status == .outputError || entry.status == .outputDenied || entry.status == .permissionDenied {
                return (sym, "var(--dif-removed)")
            }
            if entry.status == .cancelled {
                return (sym, "var(--dif-text3)")
            }
            let tint: String = switch sym {
            case "terminal": entry.status == .outputAvailable ? "var(--dif-added)" : "var(--dif-orange)"
            case "pencil.line": "var(--dif-added)"
            case "magnifyingglass": "var(--dif-accent)"
            case "globe": "var(--dif-moved-accent)"
            default: "var(--dif-text2)"
            }
            return (sym, tint)
        case let .permissionDecision(_, _, _, _, questions, resolution):
            switch resolution.decision {
            case .allowOnce, .allowAlways, .submitAnswers:
                return (questions.isEmpty ? "checkmark.shield.fill" : "questionmark.bubble.fill", "var(--dif-added)")
            case .denyOnce, .denyAlways:
                return ("hand.raised.slash.fill", "var(--dif-removed)")
            case .cancel:
                return ("hand.raised", "var(--dif-text3)")
            }
        }
    }

    @MainActor
    private static func renderPanelActivityGroupHTML(
        groupID: String,
        steps: [AlmaTimelineSegment.ActivityStep],
        repoRootPath: String?,
        fallbackThinkingDuration: TimeInterval?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        rowStateStore: AlmaTimelineRowStateStore?
    ) -> String {
        let toolEntries = steps.compactMap { step -> AlmaTimelineSegment.ToolCallEntry? in
            if case .toolCall(let e) = step { return e }
            return nil
        }
        let thinkingCount = steps.reduce(0) { count, step in
            if case .thinking = step { return count + 1 }
            return count
        }
        let permissionSteps = steps.compactMap { step -> RuntimeRequestResolution? in
            if case let .permissionDecision(_, _, _, _, _, res) = step { return res }
            return nil
        }
        let totalThinkingSeconds: TimeInterval = {
            var total: TimeInterval = 0
            for step in steps {
                if case .thinking(_, _, let dur) = step {
                    total += dur ?? 0
                }
            }
            if total <= 0, thinkingCount == 1, let fallbackThinkingDuration {
                return fallbackThinkingDuration
            }
            return total
        }()
        let totalToolDurationMs: Int? = {
            let sum = toolEntries.compactMap(\.durationMs).reduce(0, +)
            return sum > 0 ? sum : nil
        }()
        let hasFailure = toolEntries.contains {
            $0.status == .outputError || $0.status == .outputDenied || $0.status == .permissionDenied
        } || permissionSteps.contains {
            $0.decision == .denyOnce || $0.decision == .denyAlways
        }

        let summaryText = AlmaActivitySummaryFormatter.summaryText(
            thinkingCount: thinkingCount,
            toolEntries: toolEntries,
            permissionCount: permissionSteps.count,
            repoRootPath: repoRootPath
        )

        let badgeSteps = Array(steps.prefix(7))
        var badgesHTML = ""
        for (idx, step) in badgeSteps.enumerated() {
            let spec = panelStepBadgeSpec(for: step)
            let z = badgeSteps.count - idx
            badgesHTML += "<span class=\"tl-p-badge\" style=\"--badge-tint:\(spec.tintCSS);z-index:\(z);\">\(sfIcon(spec.symbol, size: 12, weight: "semibold"))</span>"
        }
        let overflowHTML = steps.count > badgeSteps.count
            ? "<span class=\"tl-p-overflow\">+\(steps.count - badgeSteps.count)</span>"
            : ""
        let durHTML = renderPanelActivityDurationHTML(
            thinkingSeconds: totalThinkingSeconds,
            toolDurationMs: totalToolDurationMs ?? 0
        )
        let failHTML = hasFailure
            ? "<span class=\"tl-p-err-icon\" title=\"\(esc(L("Some steps failed", "包含失败步骤")))\">\(sfIcon("exclamationmark.circle.fill", size: 11.5))</span>"
            : ""

        let isOpen = rowStateStore?.panelActivityExpandedByID[groupID] ?? (toolDisclosureMode == .expanded)
        var bodyHTML = ""
        for step in steps {
            switch step {
            case let .thinking(itemID, text, duration):
                bodyHTML += renderPanelThinkingHTML(
                    thinkingID: "pthink-\(groupID)-\(itemID.uuidString)",
                    text: text,
                    isStreaming: false,
                    durationSeconds: duration ?? fallbackThinkingDuration,
                    keepExpandedWhileActive: false,
                    turnIsActive: false,
                    hasSubsequentOperation: true,
                    toolDisclosureMode: toolDisclosureMode,
                    rowStateStore: rowStateStore
                )
            case .toolCall(let entry):
                bodyHTML += renderPanelUnifiedToolRowHTML(
                    rowID: "ptool-\(groupID)-\(entry.id)",
                    entry: entry,
                    style: .groupedWellRow,
                    repoRootPath: repoRootPath,
                    toolDisclosureMode: toolDisclosureMode,
                    rowStateStore: rowStateStore
                )
            case let .permissionDecision(_, requestID, title, detail, questions, resolution):
                bodyHTML += renderRuntimeRequestHTML(
                    turnID: UUID(),
                    requestID: requestID,
                    title: title,
                    detail: detail,
                    questions: questions,
                    resolution: resolution,
                    repoRootPath: repoRootPath,
                    rowStateStore: rowStateStore
                )
            }
        }

        let toneCls = (toolEntries.isEmpty && permissionSteps.isEmpty) ? " tone-thinking" : ""
        let openCls = isOpen ? " open" : ""
        return """
        <div class="tl-p-panel tl-p-activity\(toneCls)\(openCls)" data-panel-activity-id="\(esc(groupID))">
            <button type="button" class="tl-p-hdr" data-tl-action="toggle-panel-activity" data-panel-id="\(esc(groupID))">
                <span class="tl-p-badge-stack">\(badgesHTML)</span>
                <span class="tl-p-summary">\(esc(summaryText))</span>
                \(overflowHTML)
                <span class="tl-spacer"></span>
                \(failHTML)
                \(durHTML)
                \(sfIcon("chevron.right", size: 9.5, extraClass: "tl-p-chevron", weight: "bold"))
            </button>
            <div class="tl-p-collapse">
                <div class="tl-collapse-inner">
                    <div class="tl-p-body">\(bodyHTML)</div>
                </div>
            </div>
        </div>
        """
    }

    @MainActor
    static func renderPanelActivityDurationHTML(
        thinkingSeconds: TimeInterval,
        toolDurationMs: Int
    ) -> String {
        guard let breakdown = AlmaActivityDurationBreakdown(
            thinkingSeconds: thinkingSeconds,
            toolDurationMs: toolDurationMs
        ) else {
            return ""
        }

        let posix = Locale(identifier: "en_US_POSIX")
        let singleCls = breakdown.hasBoth ? "" : " single"
        let placeholderIcon = "<span class=\"tl-p-time-icon placeholder\" aria-hidden=\"true\"></span>"
        var thinkIconHTML = placeholderIcon
        var toolIconHTML = placeholderIcon
        var segsHTML = ""
        var attrs: [String] = []

        if breakdown.hasThinking {
            let flex = String(format: "%.2f", locale: posix, breakdown.thinkBarPercent)
            thinkIconHTML = "<span class=\"tl-p-time-icon think\">\(sfIcon("brain", size: 10.5, weight: "semibold"))</span>"
            segsHTML += "<span class=\"tl-p-time-bar-seg think\" style=\"flex:\(flex) 1 0%\"></span>"
            attrs.append("data-tt-think-label=\"\(esc(L("Thinking", "思考时间")))\"")
            attrs.append("data-tt-think-val=\"\(esc(breakdown.thinkingText))\"")
            attrs.append("data-tt-think-pct=\"\(esc(breakdown.thinkPercentText))\"")
        }
        if breakdown.hasTool {
            let flex = String(format: "%.2f", locale: posix, breakdown.toolBarPercent)
            toolIconHTML = "<span class=\"tl-p-time-icon tool\">\(sfIcon("wrench.and.screwdriver", size: 10, weight: "semibold"))</span>"
            segsHTML += "<span class=\"tl-p-time-bar-seg tool\" style=\"flex:\(flex) 1 0%\"></span>"
            attrs.append("data-tt-tool-label=\"\(esc(L("Tools", "工具时间")))\"")
            attrs.append("data-tt-tool-val=\"\(esc(breakdown.toolText))\"")
            attrs.append("data-tt-tool-pct=\"\(esc(breakdown.toolPercentText))\"")
        }
        attrs.append("data-tt-total-label=\"\(esc(L("Total", "总耗时")))\"")
        attrs.append("data-tt-total-val=\"\(esc(breakdown.totalText))\"")

        return """
        <span class="tl-p-time-host" \(attrs.joined(separator: " "))>
            <span class="tl-p-dur tl-p-dur-total">\(esc(breakdown.totalText))</span>
            <span class="tl-p-time-bar-group">
                \(thinkIconHTML)
                <span class="tl-p-time-bar\(singleCls)">\(segsHTML)</span>
                \(toolIconHTML)
            </span>
        </span>
        """
    }

    @MainActor
    private static func renderPanelToolGroupHTML(
        groupID: String,
        entries: [AlmaTimelineSegment.ToolCallEntry],
        repoRootPath: String?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        rowStateStore: AlmaTimelineRowStateStore?
    ) -> String {
        let isRunning = entries.contains(where: \.isRunning)
        let hasError = entries.contains {
            $0.status == .outputError || $0.status == .outputDenied || $0.status == .permissionDenied
        }
        let summaryTitle: String = {
            if entries.count == 1, let first = entries.first {
                return AlmaPathFormatter.shortenPaths(in: first.displayTitle, repoRootPath: repoRootPath)
            }
            let running = entries.filter(\.isRunning).count
            if running > 0 {
                return L("Running \(entries.count) tools…", "正在执行 \(entries.count) 个工具…")
            }
            return L("\(entries.count) tool calls", "\(entries.count) 次工具调用")
        }()
        let totalDurationMs: Int? = {
            let sum = entries.compactMap(\.durationMs).reduce(0, +)
            return sum > 0 ? sum : nil
        }()
        let leadSymbol = entries.count == 1
            ? almaToolSymbol(kind: entries[0].displayKind, title: entries[0].displayTitle)
            : "wrench.and.screwdriver"
        let countChip = entries.count > 1
            ? "<span class=\"tl-p-overflow\">\(entries.count)</span>"
            : ""
        let durHTML: String = {
            if let runningCommandStart = entries.filter({ $0.isRunning && $0.isCommandExecutionPanelTool }).map(\.createdAt).min() {
                return renderDelayedRunningTimerPillHTML(startedAt: runningCommandStart)
            }
            return totalDurationMs.map { "<span class=\"tl-p-dur\">\(esc(formatDurationMs($0)))</span>" } ?? ""
        }()
        let statusHTML: String = {
            if isRunning {
                let activeOrbMode = entries.first(where: \.isRunning).map {
                    panelToolOrbMode(for: almaToolSymbol(kind: $0.displayKind, title: $0.displayTitle), isPreparing: $0.status == .inputStreaming)
                } ?? "orbits"
                return "<span class=\"tl-p-status-running\">\(orbCanvas(mode: activeOrbMode, size: 12, colorToken: "orange"))<span class=\"tl-p-shimmer-orange\">\(esc(L("Running", "运行中")))</span></span>"
            }
            if hasError {
                if entries.count == 1, let exitCode = entries[0].nonZeroExitCode {
                    return "<span class=\"tl-p-err-badge\">\(sfIcon("xmark.circle.fill", size: 11.5))<span class=\"tl-p-err-code\">\(esc(L("exit \(exitCode)", "退出码 \(exitCode)")))</span></span>"
                }
                return "<span class=\"tl-p-err-icon\">\(sfIcon("xmark.circle.fill", size: 11.5))</span>"
            }
            return "<span class=\"tl-p-ok-icon\">\(sfIcon("checkmark.circle.fill", size: 11.5))</span>"
        }()

        let isOpen = rowStateStore?.panelActivityExpandedByID[groupID] ?? (toolDisclosureMode == .expanded)
        var bodyHTML = ""
        for entry in entries {
            bodyHTML += renderPanelUnifiedToolRowHTML(
                rowID: "ptool-\(groupID)-\(entry.id)",
                entry: entry,
                style: .groupedWellRow,
                repoRootPath: repoRootPath,
                toolDisclosureMode: toolDisclosureMode,
                rowStateStore: rowStateStore
            )
        }
        let runningCls = isRunning ? " running" : ""
        let openCls = isOpen ? " open" : ""
        return """
        <div class="tl-p-panel tone-tool\(runningCls)\(openCls)" data-panel-activity-id="\(esc(groupID))">
            <button type="button" class="tl-p-hdr" data-tl-action="toggle-panel-activity" data-panel-id="\(esc(groupID))">
                <span class="tl-p-tool-lead">\(sfIcon(leadSymbol, size: 12, weight: "semibold"))</span>
                <span class="tl-p-summary strong">\(esc(summaryTitle))</span>
                \(countChip)
                <span class="tl-spacer"></span>
                \(durHTML)
                \(statusHTML)
                \(sfIcon("chevron.right", size: 9.5, extraClass: "tl-p-chevron", weight: "bold"))
            </button>
            <div class="tl-p-collapse">
                <div class="tl-collapse-inner">
                    <div class="tl-p-body">\(bodyHTML)</div>
                </div>
            </div>
        </div>
        """
    }

    @MainActor
    private static func renderPanelActiveToolPanelHTML(
        panelID: String,
        entries: [AlmaTimelineSegment.ToolCallEntry],
        repoRootPath: String?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        rowStateStore: AlmaTimelineRowStateStore?
    ) -> String {
        let isMultiRow = entries.count > 1
        var rowsHTML = ""
        for (idx, entry) in entries.enumerated() {
            let sep = idx > 0 ? "<div class=\"tl-p-row-sep\"></div>" : ""
            rowsHTML += sep + renderPanelUnifiedToolRowHTML(
                rowID: "ptool-\(panelID)-\(entry.id)",
                entry: entry,
                style: .panelRow(isMultiRow: isMultiRow),
                repoRootPath: repoRootPath,
                toolDisclosureMode: toolDisclosureMode,
                rowStateStore: rowStateStore
            )
        }
        return "<div class=\"tl-p-panel tl-p-tool-panel tone-tool\">\(rowsHTML)</div>"
    }

    private enum PanelToolRowStyle {
        case panelRow(isMultiRow: Bool)
        case groupedWellRow
    }

    @MainActor
    private static func renderPanelUnifiedToolRowHTML(
        rowID: String,
        entry: AlmaTimelineSegment.ToolCallEntry,
        style: PanelToolRowStyle,
        repoRootPath: String?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        rowStateStore: AlmaTimelineRowStateStore?
    ) -> String {
        let shortenedTitle = AlmaPathFormatter.shortenPaths(in: entry.displayTitle, repoRootPath: repoRootPath)
        let shortenedInput = entry.displayInput.flatMap { $0.isEmpty ? nil : AlmaPathFormatter.shortenPaths(in: $0, repoRootPath: repoRootPath) }
        let shortenedOutput = entry.displayOutput.flatMap { $0.isEmpty ? nil : AlmaPathFormatter.shortenPaths(in: $0, repoRootPath: repoRootPath) }
        let isFailedOutput = entry.status == .outputError || entry.status == .outputDenied || entry.status == .permissionDenied
        let isGroupedWell: Bool = {
            if case .groupedWellRow = style { return true }
            return false
        }()
        let hasPayload = !(shortenedInput ?? "").isEmpty || !(shortenedOutput ?? "").isEmpty
        let canToggle = isGroupedWell ? (hasPayload || entry.isRunning) : (hasPayload || !entry.isReadFileTool)
        let showsChevron = isGroupedWell ? hasPayload : (hasPayload || !entry.isReadFileTool)

        let defaultOpen: Bool = switch style {
        case .panelRow(let isMultiRow):
            switch toolDisclosureMode {
            case .minimal: false
            case .collapsed:
                entry.isFileReadWriteTool ? false : entry.isRunning
            case .expanded:
                entry.isReadFileTool ? entry.hasOutput : (isMultiRow ? (entry.isRunning || entry.hasOutput) : true)
            }
        case .groupedWellRow:
            entry.initialDetailExpanded(disclosureMode: toolDisclosureMode)
        }
        let isOpen = rowStateStore?.panelToolExpandedByID[rowID] ?? defaultOpen

        let symbol = almaToolSymbol(kind: entry.displayKind, title: entry.displayTitle)
        let iconCls = isFailedOutput ? "error" : (isGroupedWell ? "muted" : (entry.isRunning ? "running" : "accent"))
        let kindHTML: String = {
            guard let kind = entry.displayKind, !kind.isEmpty else { return "" }
            return "<span class=\"tl-p-kind-chip\">\(esc(kind))</span>"
        }()
        let durHTML: String = {
            if let ms = entry.durationMs {
                return "<span class=\"tl-p-dur\">\(esc(formatDurationMs(ms)))</span>"
            }
            if entry.isRunning && entry.isCommandExecutionPanelTool {
                return renderDelayedRunningTimerPillHTML(startedAt: entry.createdAt)
            }
            return ""
        }()
        let statusHTML: String = {
            switch entry.status {
            case .inputStreaming:
                let mode = panelToolOrbMode(for: symbol, isPreparing: true)
                return "<span class=\"tl-p-status-running\">\(orbCanvas(mode: mode, size: 12, colorToken: "orange"))<span class=\"tl-p-shimmer-orange\">\(esc(L("Preparing", "准备中")))</span></span>"
            case .inputAvailable:
                let mode = panelToolOrbMode(for: symbol, isPreparing: false)
                return "<span class=\"tl-p-status-running\">\(orbCanvas(mode: mode, size: 12, colorToken: "orange"))<span class=\"tl-p-shimmer-orange\">\(esc(L("Running", "运行中")))</span></span>"
            case .permissionRequested, .approvalRequested:
                return "<span class=\"tl-p-status-pill warn\">\(esc(L("Approval", "待审批")))</span>"
            case .approvalResponded:
                return "<span class=\"tl-p-status-pill accent\">\(esc(L("Approved", "已处理")))</span>"
            case .outputAvailable:
                return "<span class=\"tl-p-ok-icon\">\(sfIcon("checkmark.circle.fill", size: 11.5))</span>"
            case .outputError, .outputDenied, .permissionDenied:
                if let exitCode = entry.nonZeroExitCode {
                    return "<span class=\"tl-p-err-badge\">\(sfIcon("xmark.circle.fill", size: 11.5))<span class=\"tl-p-err-code\">\(esc(L("exit \(exitCode)", "退出码 \(exitCode)")))</span></span>"
                }
                return "<span class=\"tl-p-err-icon\">\(sfIcon("xmark.circle.fill", size: 11.5))</span>"
            case .cancelled:
                return "<span class=\"tl-p-status-pill muted\">\(esc(L("Cancelled", "已取消")))</span>"
            }
        }()

        var payloadSections = ""
        if let shortenedInput {
            payloadSections += """
            <div class="tl-p-sec-lbl">\(esc(L("Input", "输入")))</div>
            <div class="tl-p-well-box input"><pre class="tl-p-pre">\(esc(shortenedInput))</pre></div>
            """
        }
        if let shortenedOutput {
            let showOutput = rowStateStore?.panelToolShowOutputByID[rowID] ?? entry.initialOutputExpanded(disclosureMode: toolDisclosureMode)
            let outputWellCls = isFailedOutput ? "error" : "output"
            let preCls = isFailedOutput ? "tl-p-pre error" : "tl-p-pre"
            if entry.isCommandTool {
                let lineCount = shortenedOutput.split(separator: "\n", omittingEmptySubsequences: false).count
                let toggleLabel = showOutput
                    ? L("Hide output", "收起输出")
                    : L("Output (\(lineCount) lines)", "查看输出（\(lineCount) 行）")
                let outOpenCls = showOutput ? " open" : ""
                payloadSections += """
                <div class="tl-p-output-wrap\(outOpenCls)" data-panel-output-id="\(esc(rowID))">
                    <button type="button" class="tl-p-output-toggle" data-tl-action="toggle-panel-tool-output" data-panel-id="\(esc(rowID))" data-label-open="\(esc(L("Hide output", "收起输出")))" data-label-closed="\(esc(L("Output (\(lineCount) lines)", "查看输出（\(lineCount) 行）")))">
                        <span>\(esc(toggleLabel))</span>
                        \(sfIcon("chevron.right", size: 9.5, extraClass: "tl-p-chevron", weight: "bold"))
                    </button>
                    <div class="tl-p-output-collapse">
                        <div class="tl-collapse-inner">
                            <div class="tl-p-well-box \(outputWellCls)"><pre class="\(preCls)">\(esc(shortenedOutput))</pre></div>
                        </div>
                    </div>
                </div>
                """
            } else {
                payloadSections += """
                <div class="tl-p-sec-lbl">\(esc(L("Output", "输出")))</div>
                <div class="tl-p-well-box \(outputWellCls)"><pre class="\(preCls)">\(esc(shortenedOutput))</pre></div>
                """
            }
        }
        let bodyHTML: String = payloadSections.isEmpty ? "" : """
        <div class="tl-p-tool-collapse">
            <div class="tl-collapse-inner">
                <div class="tl-p-tool-payload">\(payloadSections)</div>
            </div>
        </div>
        """

        let containerCls = isGroupedWell ? "tl-p-tool-well" : "tl-p-tool-item"
        let stateCls = isFailedOutput ? " error" : (entry.isRunning ? " running" : "")
        let openCls = (isOpen && !payloadSections.isEmpty) ? " open" : ""
        let clickCls = (canToggle && !payloadSections.isEmpty) ? " clickable" : ""
        let chevronHTML = showsChevron && !payloadSections.isEmpty
            ? sfIcon("chevron.right", size: 9.5, extraClass: "tl-p-chevron", weight: "bold")
            : ""
        let actionAttr = (canToggle && !payloadSections.isEmpty) ? " data-tl-action=\"toggle-panel-tool\" data-panel-id=\"\(esc(rowID))\"" : ""
        return """
        <div class="\(containerCls)\(stateCls)\(openCls)" data-panel-tool-id="\(esc(rowID))">
            <button type="button" class="tl-p-tool-hdr\(clickCls)"\(actionAttr)>
                <span class="tl-p-tool-sym \(iconCls)">\(sfIcon(symbol, size: 12, weight: "semibold"))</span>
                <span class="tl-p-tool-title">\(esc(shortenedTitle))</span>
                \(kindHTML)
                <span class="tl-spacer"></span>
                \(durHTML)
                \(statusHTML)
                \(chevronHTML)
            </button>
            \(bodyHTML)
        </div>
        """
    }

    @MainActor
    private static func renderPanelThinkingHTML(
        thinkingID: String,
        text: String,
        isStreaming: Bool,
        durationSeconds: TimeInterval?,
        keepExpandedWhileActive: Bool,
        turnIsActive: Bool,
        hasSubsequentOperation: Bool,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        rowStateStore: AlmaTimelineRowStateStore?
    ) -> String {
        let trimmed = AlmaThinkingBlockView.normalizedDisplayText(text)
        guard !trimmed.isEmpty || isStreaming else { return "" }
        let visuallyStreaming = isStreaming && turnIsActive && !hasSubsequentOperation
        let defaultOpen = (toolDisclosureMode == .minimal)
            || (toolDisclosureMode == .expanded)
            || visuallyStreaming
            || keepExpandedWhileActive
        let isOpen = rowStateStore?.panelThinkingExpandedByID[thinkingID] ?? defaultOpen

        let title: String
        if visuallyStreaming {
            title = L("Thinking…", "思考中…")
        } else if let durationSeconds, durationSeconds >= 0.5 {
            let rounded = Int(durationSeconds.rounded())
            title = L("Thought for \(rounded) seconds", "思考了 \(rounded) 秒")
        } else {
            title = L("Thought", "已思考")
        }

        let iconHTML = visuallyStreaming
            ? orbCanvas(mode: "rubik", size: 14, colorToken: "text")
            : "<span class=\"tl-p-think-icon\">\(sfIcon("brain", size: 10.5, weight: "semibold"))</span>"
        let titleCls = visuallyStreaming ? "tl-shimmer-text" : "tl-p-think-title"
        let openCls = isOpen ? " open" : ""
        let liveCls = visuallyStreaming ? " live" : ""
        let thinkContent: String = visuallyStreaming
            ? "<span class=\"tl-think-visible\"></span>"
            : esc(trimmed).replacingOccurrences(of: "\n", with: "<br/>")
        let rawAttr = visuallyStreaming ? " data-raw-text=\"\(esc(trimmed))\"" : ""

        return """
        <div class="tl-p-think\(openCls)\(liveCls)" data-panel-think-id="\(esc(thinkingID))">
            <button type="button" class="tl-p-think-pill" data-tl-action="toggle-panel-thinking" data-panel-id="\(esc(thinkingID))">
                \(iconHTML)
                <span class="\(titleCls)">\(esc(title))</span>
                \(sfIcon("chevron.right", size: 9.5, extraClass: "tl-p-chevron", weight: "bold"))
            </button>
            <div class="tl-p-think-collapse">
                <div class="tl-collapse-inner">
                    <div class="tl-p-think-box\(liveCls)">
                        <div class="tl-think-body" data-think-key="\(esc(thinkingID))" data-streaming="\(visuallyStreaming ? "1" : "0")"\(rawAttr)>\(thinkContent)</div>
                    </div>
                </div>
            </div>
        </div>
        """
    }

    private static func renderDelayedRunningTimerPillHTML(
        startedAt: Date,
        minElapsedMs: Int = 5000,
        now: Date = Date()
    ) -> String {
        let elapsedMs = max(0, Int((now.timeIntervalSince(startedAt) * 1000).rounded()))
        let startedAtMs = Int64((startedAt.timeIntervalSince1970 * 1000).rounded())
        let initialElapsed = AlmaActiveElapsedTimerPill.formatElapsed(seconds: elapsedMs / 1000)
        let hiddenCls = elapsedMs > minElapsedMs ? "" : " is-hidden"
        return """
        <span class="tl-p-timer-pill is-tool-live\(hiddenCls)" data-started-at-ms="\(startedAtMs)" data-min-elapsed-ms="\(minElapsedMs)">
            \(sfIcon("clock", size: 9.5))
            <span class="tl-p-timer-val">\(esc(initialElapsed))</span>
        </span>
        """
    }

    private static func panelToolOrbMode(for symbol: String, isPreparing: Bool) -> String {
        switch symbol {
        case "globe", "magnifyingglass", "doc.text":
            return "globe"
        case "pencil.line":
            return "web"
        default:
            return isPreparing ? "morph" : "orbits"
        }
    }

    private static func resolvePanelRunningBarState(
        turn: AgentTurnRecord,
        hasReplyContent: Bool,
        showsThinkingFallback: Bool
    ) -> (orbMode: String, colorToken: String, label: String) {
        for item in turn.items.reversed() {
            switch item.kind {
            case .runtimeRequest(_, _, _, _, let resolution) where resolution == nil:
                return ("morph", "orange", L("Waiting for confirmation…", "等待确认…"))
            case let .toolCall(_, _, _, _, _, status, _, _) where status == .permissionRequested || status == .approvalRequested:
                return ("morph", "orange", L("Waiting for approval…", "等待授权…"))
            default:
                continue
            }
        }
        for item in turn.items.reversed() {
            if case let .subagent(_, _, _, _, _, status, _, _, _, _, _, _, _) = item.kind, status.isActive {
                return ("orbits", "indigo", L("Running subagents…", "正在执行子任务…"))
            }
        }
        for item in turn.items.reversed() {
            if case let .toolCall(_, title, kind, _, _, status, _, _) = item.kind, !status.isTerminal {
                let symbol = almaToolSymbol(kind: kind, title: title)
                let mode = panelToolOrbMode(for: symbol, isPreparing: status == .inputStreaming)
                let label = status == .inputStreaming ? L("Preparing tools…", "正在准备工具…") : L("Running tools…", "正在执行…")
                return (mode, "orange", label)
            }
        }
        for item in turn.items.reversed() {
            if case let .thinking(_, isStreaming, _) = item.kind, isStreaming {
                return ("rubik", "text", L("Thinking…", "思考中…"))
            }
        }
        if showsThinkingFallback && turn.items.isEmpty && !hasReplyContent {
            return ("rubik", "text", L("Thinking…", "思考中…"))
        }
        if turn.items.isEmpty && !hasReplyContent && !showsThinkingFallback {
            return ("morph", "text", L("Analyzing…", "正在分析…"))
        }
        if hasReplyContent {
            return ("orbits", "text", L("Following the thread…", "正在跟进…"))
        }
        return ("orbits", "text", L("Following the thread…", "正在跟进…"))
    }

    @MainActor
    private static func renderPanelRunningBarHTML(
        turn: AgentTurnRecord,
        hasReplyContent: Bool,
        showsThinkingFallback: Bool,
        liveness: AgentRunLivenessSnapshot? = nil
    ) -> String {
        let state = resolvePanelRunningBarState(
            turn: turn,
            hasReplyContent: hasReplyContent,
            showsThinkingFallback: showsThinkingFallback
        )
        let now = Date()
        let elapsedSeconds = max(0, Int(now.timeIntervalSince(turn.startedAt)))
        let initialElapsed = AlmaActiveElapsedTimerPill.formatElapsed(seconds: elapsedSeconds)
        let startedAtMs = Int64((turn.startedAt.timeIntervalSince1970 * 1000).rounded())

        let fallbackCmdStats = AgentRunLivenessSnapshot.activeCommandStats(for: turn)
        let fallbackLastActivity = AgentRunLivenessSnapshot.estimateLastActivityAt(for: turn)
        let effectiveLiveness = liveness ?? AgentRunLivenessSnapshot(
            turnID: turn.id,
            outputCharCount: AgentRunLivenessSnapshot.estimateOutputCharCount(for: turn),
            lastActivityAt: fallbackLastActivity,
            lastMainActivityAt: fallbackLastActivity,
            activeSubagentCount: turn.items.reduce(0) { acc, item in
                if case let .subagent(_, _, _, _, _, status, _, _, _, _, _, _, _) = item.kind, status.isActive {
                    return acc + 1
                }
                return acc
            },
            activeCommandToolCount: fallbackCmdStats.count,
            earliestActiveCommandStartedAt: fallbackCmdStats.earliestStartedAt,
            isWaitingApproval: turn.status == .waitingApproval
        )
        let evaluation = effectiveLiveness.evaluate(at: now)
        let lastActivityMs = Int64((effectiveLiveness.lastActivityAt.timeIntervalSince1970 * 1000).rounded())
        let lastMainActivityMs = Int64((effectiveLiveness.lastMainActivityAt.timeIntervalSince1970 * 1000).rounded())
        let lastSubagentActivityMs = effectiveLiveness.lastSubagentActivityAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0
        let activeCommandSinceMs = effectiveLiveness.earliestActiveCommandStartedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0
        let cancelingSinceMs = effectiveLiveness.cancelingSince.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0

        var metricsHTML = ""
        if let trace = turn.trace {
            if let total = trace.effectiveTotalTokens, total > 0 {
                metricsHTML += "<span class=\"tl-p-trace-pill\"><span class=\"tl-p-trace-k\">tok</span><span class=\"tl-p-trace-v\">\(esc(formatTokenCount(total)))</span></span>"
            }
            if let cached = trace.cachedInputTokens, cached > 0, let rate = trace.cacheHitRate {
                metricsHTML += "<span class=\"tl-p-trace-pill ok\"><span class=\"tl-p-trace-k\">cache</span><span class=\"tl-p-trace-v\">\(esc(AlmaMessageTraceFooter.formatCacheHitPercentage(rate)))</span></span>"
            }
        }
        if effectiveLiveness.outputCharCount > 0 {
            let formattedOut = AgentRunLivenessSnapshot.formatOutputCharCount(effectiveLiveness.outputCharCount)
            let outTitle = esc(L("Streamed output length in this turn", "本轮实时已接收内容长度"))
            metricsHTML += "<span class=\"tl-p-trace-pill out\" title=\"\(outTitle)\"><span class=\"tl-p-trace-k\">\(esc(L("out", "输出")))</span><span class=\"tl-p-trace-v\">\(esc(formattedOut))</span></span>"
        }
        if effectiveLiveness.activeSubagentCount > 0 {
            let subTitle = esc(L("Active subagents running in background", "后台运行中的子任务数"))
            metricsHTML += "<span class=\"tl-p-trace-pill subagent\" title=\"\(subTitle)\"><span class=\"tl-p-trace-k\">\(esc(L("sub", "子任务")))</span><span class=\"tl-p-trace-v\">\(effectiveLiveness.activeSubagentCount)</span></span>"
        }

        let waitingSubagentPrefix = L("Waiting for subagent", "等待子 Agent")
        let waitingCommandPrefix = L("Waiting for command", "等待命令")
        let silentPrefix = L("Silent", "静默")
        let stallPrefix = L("May be stalled", "疑似卡住")
        let cancelTimeoutLabel = L("Cancel timed out", "取消超时")
        let reconnectLabel = L("Reconnect", "重连")

        let livenessClass: String
        let livenessText: String
        let showReconnect: Bool
        switch evaluation.level {
        case .healthy:
            livenessClass = "tl-p-liveness-pill is-hidden"
            livenessText = ""
            showReconnect = false
        case .waitingForSubagent:
            livenessClass = "tl-p-liveness-pill is-waiting-subagent"
            livenessText = "\(waitingSubagentPrefix) · \(AgentRunLivenessSnapshot.formatCompactDuration(seconds: evaluation.waitingSeconds))"
            showReconnect = false
        case .waitingForCommand:
            livenessClass = "tl-p-liveness-pill is-waiting-command"
            livenessText = "\(waitingCommandPrefix) · \(AgentRunLivenessSnapshot.formatCompactDuration(seconds: evaluation.waitingSeconds))"
            showReconnect = false
        case .silent:
            livenessClass = "tl-p-liveness-pill is-silent"
            livenessText = "\(silentPrefix) \(AgentRunLivenessSnapshot.formatCompactDuration(seconds: evaluation.silentSeconds))"
            showReconnect = false
        case .suspectedStall:
            livenessClass = "tl-p-liveness-pill is-stalled"
            livenessText = "\(stallPrefix) · \(AgentRunLivenessSnapshot.formatCompactDuration(seconds: evaluation.silentSeconds))"
            showReconnect = false
        case .cancelTimeout:
            livenessClass = "tl-p-liveness-pill is-cancel-timeout"
            livenessText = cancelTimeoutLabel
            showReconnect = true
        }
        let reconnectHiddenClass = showReconnect ? "" : " is-hidden"

        return """
        <div class="tl-p-running-bar" data-turn-id="\(turn.id.uuidString)" data-last-activity-ms="\(lastActivityMs)" data-last-main-activity-ms="\(lastMainActivityMs)" data-last-subagent-activity-ms="\(lastSubagentActivityMs)" data-active-subagents="\(effectiveLiveness.activeSubagentCount)" data-subagent-has-active-command="\(effectiveLiveness.subagentHasActiveCommand ? "1" : "0")" data-active-commands="\(effectiveLiveness.activeCommandToolCount)" data-active-command-since-ms="\(activeCommandSinceMs)" data-waiting-approval="\(effectiveLiveness.isWaitingApproval ? "1" : "0")" data-canceling-since-ms="\(cancelingSinceMs)" data-waiting-subagent-prefix="\(esc(waitingSubagentPrefix))" data-waiting-command-prefix="\(esc(waitingCommandPrefix))" data-silent-prefix="\(esc(silentPrefix))" data-stall-prefix="\(esc(stallPrefix))" data-cancel-timeout-label="\(esc(cancelTimeoutLabel))">
            <span class="tl-p-run-orb">\(orbCanvas(mode: state.orbMode, size: 11.5, colorToken: state.colorToken))</span>
            <span class="tl-p-run-label tl-shimmer-text">\(esc(state.label))</span>
            \(metricsHTML)
            <span class="\(livenessClass)">\(esc(livenessText))</span>
            <button type="button" class="tl-p-reconnect-btn\(reconnectHiddenClass)" data-tl-action="force-reconnect-run" data-turn-id="\(turn.id.uuidString)" title="\(esc(L("Force close stuck session connection and reset run state", "强制断开当前卡住的会话连接并重置运行状态")))">\(esc(reconnectLabel))</button>
            <span class="tl-spacer"></span>
            <span class="tl-p-timer-pill" data-started-at-ms="\(startedAtMs)">
                \(sfIcon("clock", size: 9.5))
                <span class="tl-p-timer-val">\(esc(initialElapsed))</span>
            </span>
        </div>
        """
    }
}

// MARK: - WebKit Timeline Controller (Persistent Shell + Incremental Row Patching)

@MainActor
final class AlmaWebTimelineController: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private nonisolated static let bridgeName = "difTimelineBridge"

    struct Callbacks {
        var onLoadEarlierTurns: () -> Void = {}
        var onLoadAllTurns: () -> Void = {}
        var onOpenURL: (URL) -> OpenURLAction.Result = { _ in .systemAction }
        var onPreviewImage: (UUID, UUID) -> Void = { _, _ in } // (turnID, attachmentID)
        var onRewindTurn: (UUID) -> Void = { _ in }
        var onRollbackFiles: (UUID, Bool) -> Void = { _, _ in }
        var onOpenCitation: (UUID, Int) -> Void = { _, _ in }
        var onOpenThreadReference: (UUID, Int) -> Void = { _, _ in }
        var onOpenSessionReference: (UUID) -> Void = { _ in }
        var onOpenQuotedCodeLocation: (UUID, Int) -> Void = { _, _ in }
        var onPreviewSubagentSession: (String) -> Void = { _ in }
        var onPreviewSubagentResult: (String) -> Void = { _ in }
        var onResolveRuntimeRequest: (UUID, String, String) -> Void = { _, _, _ in } // (turnID, requestID, decision)
        var onToggleChangedFiles: (UUID, Bool?) -> Void = { _, _ in }
        var onOpenChangedFileDiff: (UUID, String) -> Void = { _, _ in }
        var onQuoteTurnReply: (UUID) -> Void = { _ in }
        var onSideChatTurnReply: (UUID) -> Void = { _ in }
        var onForkTurn: ((UUID) -> Void)? = nil
        var onForceReconnectRun: ((UUID) -> Void)? = nil
        var onSaveExtractedSkill: ((UUID) -> Void)? = nil
        var onDismissExtractedSkill: ((UUID) -> Void)? = nil
        var onRevealExtractedSkill: ((String) -> Void)? = nil
        var onAskSelection: (String) -> Void = { _ in }
        var onCiteSelection: (UUID?, String, String?, String?, String?) -> Void = { _, _, _, _, _ in }
        var onSideChatSelection: (String) -> Void = { _ in }
        var onScrollMetricsChanged: (_ offsetY: CGFloat, _ contentHeight: CGFloat, _ viewportHeight: CGFloat, _ isNearBottom: Bool, _ userDetached: Bool, _ activeTurnID: UUID?) -> Void = { _, _, _, _, _, _ in }
        var onKeyboardScrollAction: (AlmaScrollKeyAction) -> Bool = { _ in false }
        var onProgrammaticScrollStateChanged: (Bool) -> Void = { _ in }
    }

    /// Trailing-edge AppKit overlay vertical scrollbar pinned to `ContainerView.bounds.maxX` so WebKit's
    /// out-of-process `RemoteLayerTree` never flashes a stale scrollbar in the middle during container widening.
    @MainActor
    final class OverlayScrollerView: NSView {
        var onSeekScrollTop: ((CGFloat) -> Void)?

        private let thumbLayer = CALayer()
        private var trackingAreaRef: NSTrackingArea?
        private var scrollTop: CGFloat = 0
        private var scrollHeight: CGFloat = 0
        private var clientHeight: CGFloat = 0
        private var bottomInset: CGFloat = 0
        private var isDarkTheme: Bool = true
        private var isHoveringTrack = false
        private var isDraggingThumb = false
        private var dragStartWindowY: CGFloat = 0
        private var dragStartScrollTop: CGFloat = 0
        private var isVisible = false
        private var suppressFlashUntil: CFTimeInterval = 0
        private nonisolated(unsafe) var hideWorkItem: DispatchWorkItem?

        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false
            thumbLayer.cornerRadius = 3
            thumbLayer.opacity = 0
            layer?.addSublayer(thumbLayer)
            updateThumbColor()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            hideWorkItem?.cancel()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard hasScrollableOverflow, (isVisible || isHoveringTrack || isDraggingThumb) else {
                return nil
            }
            return bounds.contains(point) ? self : nil
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingAreaRef {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingAreaRef = area
        }

        override func layout() {
            super.layout()
            layoutThumb(animated: false)
        }

        override func mouseEntered(with event: NSEvent) {
            guard hasScrollableOverflow else { return }
            isHoveringTrack = true
            revealTemporarily(autoHide: false)
            layoutThumb(animated: false)
        }

        override func mouseExited(with event: NSEvent) {
            isHoveringTrack = false
            if !isDraggingThumb {
                scheduleHide(delay: 0.55)
            }
            layoutThumb(animated: false)
        }

        override func mouseDown(with event: NSEvent) {
            guard hasScrollableOverflow else { return }
            let pt = convert(event.locationInWindow, from: nil)
            let track = trackRect
            let thumb = thumbRect(in: track)
            if thumb.insetBy(dx: -4, dy: -6).contains(pt) {
                isDraggingThumb = true
                dragStartWindowY = event.locationInWindow.y
                dragStartScrollTop = scrollTop
                revealTemporarily(autoHide: false)
                layoutThumb(animated: false)
            } else if track.height > 1 {
                let clampedThumbY = max(track.minY, min(track.maxY - thumb.height, pt.y - thumb.height * 0.5))
                let denom = max(1, track.height - thumb.height)
                let fraction = (clampedThumbY - track.minY) / denom
                let targetY = max(0, min(maxScrollTop, fraction * maxScrollTop))
                scrollTop = targetY
                onSeekScrollTop?(targetY)
                revealTemporarily(autoHide: true)
                layoutThumb(animated: false)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDraggingThumb, hasScrollableOverflow else { return }
            let track = trackRect
            let thumb = thumbRect(in: track)
            let denom = max(1, track.height - thumb.height)
            let deltaWindowY = event.locationInWindow.y - dragStartWindowY
            // AppKit window Y increases upward, while flipped view Y increases downward.
            let deltaTrackY = -deltaWindowY
            let deltaScroll = (deltaTrackY / denom) * maxScrollTop
            let targetY = max(0, min(maxScrollTop, dragStartScrollTop + deltaScroll))
            scrollTop = targetY
            onSeekScrollTop?(targetY)
            layoutThumb(animated: false)
        }

        override func mouseUp(with event: NSEvent) {
            guard isDraggingThumb else { return }
            isDraggingThumb = false
            if !isHoveringTrack {
                scheduleHide(delay: 0.7)
            }
            layoutThumb(animated: false)
        }

        func updateAppearance(isDark: Bool) {
            guard isDarkTheme != isDark else { return }
            isDarkTheme = isDark
            updateThumbColor()
        }

        func updateBottomInset(_ inset: CGFloat) {
            let clamped = max(0, inset)
            guard abs(bottomInset - clamped) > 0.5 else { return }
            bottomInset = clamped
            layoutThumb(animated: false)
        }

        func noteContainerWidthChanged() {
            suppressFlashUntil = CACurrentMediaTime() + 0.34
            if !isHoveringTrack && !isDraggingThumb {
                hideImmediately()
            } else {
                layoutThumb(animated: false)
            }
        }

        func noteUserScrollActivity() {
            suppressFlashUntil = 0
            guard hasScrollableOverflow else { return }
            revealTemporarily(autoHide: !isHoveringTrack && !isDraggingThumb)
        }

        func updateMetrics(scrollTop: CGFloat, scrollHeight: CGFloat, clientHeight: CGFloat, isUserScroll: Bool) {
            let prevTop = self.scrollTop
            self.scrollTop = max(0, scrollTop)
            self.scrollHeight = max(0, scrollHeight)
            self.clientHeight = max(0, clientHeight)

            if !hasScrollableOverflow {
                hideImmediately()
                return
            }

            layoutThumb(animated: false)

            if isUserScroll {
                suppressFlashUntil = 0
                revealTemporarily(autoHide: !isHoveringTrack && !isDraggingThumb)
            } else if abs(self.scrollTop - prevTop) > 1.0 && CACurrentMediaTime() > suppressFlashUntil && isVisible {
                scheduleHide(delay: 0.85)
            }
        }

        private var maxScrollTop: CGFloat {
            max(0, scrollHeight - clientHeight)
        }

        private var hasScrollableOverflow: Bool {
            clientHeight > 20 && scrollHeight > clientHeight + 2
        }

        private var trackRect: CGRect {
            let topPad: CGFloat = 4
            let bottomPad: CGFloat = max(4, bottomInset + 4)
            let h = max(0, bounds.height - topPad - bottomPad)
            return CGRect(x: 0, y: topPad, width: bounds.width, height: h)
        }

        private func thumbRect(in track: CGRect) -> CGRect {
            guard hasScrollableOverflow, track.height > 12 else { return .zero }
            let ratio = max(0.02, min(1.0, clientHeight / max(1, scrollHeight)))
            let minH: CGFloat = min(track.height, 26)
            let thumbH = max(minH, (track.height * ratio).rounded())
            let travel = max(0, track.height - thumbH)
            let progress = maxScrollTop > 0 ? max(0, min(1, scrollTop / maxScrollTop)) : 0
            let thumbY = track.minY + travel * progress
            let pillWidth: CGFloat = (isHoveringTrack || isDraggingThumb) ? 7.5 : 5.5
            let trailingPad: CGFloat = 2.5
            let pillX = bounds.width - trailingPad - pillWidth
            return CGRect(x: pillX, y: thumbY, width: pillWidth, height: thumbH)
        }

        private func updateThumbColor() {
            let base = isDarkTheme
                ? NSColor.white.withAlphaComponent((isHoveringTrack || isDraggingThumb) ? 0.56 : 0.36)
                : NSColor.black.withAlphaComponent((isHoveringTrack || isDraggingThumb) ? 0.48 : 0.30)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumbLayer.backgroundColor = base.cgColor
            CATransaction.commit()
        }

        private func layoutThumb(animated: Bool) {
            let rect = thumbRect(in: trackRect)
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            thumbLayer.frame = rect
            thumbLayer.cornerRadius = rect.width * 0.5
            CATransaction.commit()
            updateThumbColor()
        }

        private func revealTemporarily(autoHide: Bool) {
            guard hasScrollableOverflow else { return }
            hideWorkItem?.cancel()
            hideWorkItem = nil
            if !isVisible {
                isVisible = true
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.10)
                thumbLayer.opacity = 1
                CATransaction.commit()
            }
            if autoHide {
                scheduleHide(delay: 0.85)
            }
        }

        private func scheduleHide(delay: TimeInterval) {
            hideWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.isHoveringTrack, !self.isDraggingThumb else { return }
                self.isVisible = false
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.24)
                self.thumbLayer.opacity = 0
                CATransaction.commit()
            }
            hideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }

        private func hideImmediately() {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            if isVisible || thumbLayer.opacity > 0 {
                isVisible = false
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                thumbLayer.opacity = 0
                CATransaction.commit()
            }
        }
    }

    final class ContainerView: NSView {
        static let overlayScrollerWidth: CGFloat = 12
        weak var webView: NSView?
        weak var overlayScroller: NSView?
        var onWidthChanged: (() -> Void)?
        var onVisibilityOrWindowChanged: (() -> Void)?
        private var lastWidth: CGFloat = 0

        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onVisibilityOrWindowChanged?()
        }

        override func viewDidHide() {
            super.viewDidHide()
            onVisibilityOrWindowChanged?()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            onVisibilityOrWindowChanged?()
        }

        override func setFrameSize(_ newSize: NSSize) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            super.setFrameSize(newSize)
            layoutChildren()
            CATransaction.commit()
            if newSize.width > 1, abs(lastWidth - newSize.width) > 0.5 {
                lastWidth = newSize.width
                onWidthChanged?()
            }
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layoutChildren()
            CATransaction.commit()
        }

        private func layoutChildren() {
            if let webView, webView.frame != bounds {
                webView.frame = bounds
            }
            if let overlayScroller {
                let w = min(Self.overlayScrollerWidth, bounds.width)
                let target = CGRect(x: max(0, bounds.width - w), y: 0, width: w, height: bounds.height)
                if overlayScroller.frame != target {
                    overlayScroller.frame = target
                }
            }
        }
    }

    let containerView: ContainerView
    let webView: AlmaWKWebView
    private let overlayScroller: OverlayScrollerView
    private let userContentController: WKUserContentController
    let selectionCoordinator = AlmaMarkdownSelectionCoordinator()

    var callbacks = Callbacks()
    weak var rowStateStore: AlmaTimelineRowStateStore?
    weak var selectionPillHost: AlmaSelectionPillHost?

    private var hasShellLoaded = false
    private var activeNavigation: WKNavigation? = nil
    private var isShellReady = false
    private var activeThreadID: UUID? = nil
    private var activeThread: AgentThreadRecord? = nil
    private var activeRepoRootPath: String? = nil
    private var activeToolDisclosureMode: Settings.AgentToolDisclosureMode = .collapsed
    private var activeDisplayStyle: Settings.AgentTimelineDisplayStyle = .panels
    private var activeSendAnimationStyle: Settings.AgentSendAnimationStyle = .floatSheen
    private var activeColorScheme: ColorScheme = .dark
    private var activeTypography: MarkdownTypographyStyle = .current()
    private var activeLiquidGlass: Bool = false
    private var activeGeometry = AlmaWebTimelineGeometry(
        viewportWidth: 800,
        columnOriginX: 0,
        contentWidth: 720,
        topPadding: 14,
        bottomSpacerHeight: 80,
        scrollerBottomInset: 0
    )

    struct WebCitationHighlight: Equatable {
        let turnID: UUID
        let snippetText: String
        let prefix: String?
        let suffix: String?
    }

    private struct PendingScrollRequest {
        enum Target {
            case top
            case bottom(fromSend: Bool = false)
            case turn(UUID, centerInViewport: Bool, flashHighlight: Bool, citation: WebCitationHighlight? = nil)
        }
        var target: Target
        var animated: Bool
    }

    private struct RenderedRowSnapshot: Equatable {
        var topSpacing: Double
        var scrollUUID: UUID?
        var html: String
    }

    private var renderedSignaturesByKey: [String: Int] = [:]
    private var latestRecentSentTurnIDs: Set<UUID> = []
    private var animatedUserEntryTurnIDs: Set<UUID> = []
    private var renderedRowSnapshotsByKey: [String: RenderedRowSnapshot] = [:]
    private var renderedRowOrder: [String] = []
    private var renderedTargetIDs: Set<UUID> = []
    private var latestRows: [AlmaWebTimelineRow] = []
    private var pendingPatchAfterReady = false
    private var pendingInitialPlacement: TimelineInitialScrollPlacement? = nil
    private var pendingScrollRequest: PendingScrollRequest? = nil
    private var lastAppliedClearSelectionToken: Int = 0
    private var lastAppliedSnapToBottomToken: Int = 0
    private var lastAppliedSendScrollToken: Int = 0
    private nonisolated(unsafe) var revealSafetyWorkItem: DispatchWorkItem? = nil
    private nonisolated(unsafe) var pendingGeometryPatchWorkItem: DispatchWorkItem? = nil
    private nonisolated(unsafe) var hasPendingGeometryPatch = false
    private var lastGeometryPatchSentAt: CFTimeInterval = 0
    private var lastSentBottomInsetAnimationToken: Int = 0
    private var lastPatchFallbackAttemptAt: CFTimeInterval = 0
    private let viewportPrewarmer = AlmaWebViewportPrewarmer()
    private var lastPrewarmedKey: String = ""
    private var activePrewarmKey: String = ""
    private var lastInitialPlacementWasBottom: Bool = true

    private struct ContextTurnState {
        let turnID: UUID
        let threadID: UUID?
        let threadGen: Int?
        let clientPoint: CGPoint?
        let receivedAt: CFTimeInterval
    }

    private var activeTracePopover: NSPopover? = nil
    private var currentSelectionText: String = ""
    private var currentSelectionTurnID: UUID? = nil
    private var lastContextTurnState: ContextTurnState? = nil
    private var activeThreadGen: Int = 0
    private var isSlotVisible: Bool = true
    private var lastSentSuspendedState: Bool? = nil
    private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol? = nil
    private nonisolated(unsafe) var appHideObserver: NSObjectProtocol? = nil
    private nonisolated(unsafe) var appUnhideObserver: NSObjectProtocol? = nil
    private nonisolated(unsafe) var appBecomeActiveObserver: NSObjectProtocol? = nil
    private nonisolated(unsafe) var appResignActiveObserver: NSObjectProtocol? = nil
    private nonisolated(unsafe) var glassAppearanceObserver: NSObjectProtocol? = nil
    private weak var observedWindow: NSWindow? = nil

    static func resolveSuspendedState(
        isSlotVisible: Bool,
        appIsRunning: Bool,
        appIsActive: Bool,
        appIsHidden: Bool,
        containerIsHiddenOrHasHiddenAncestor: Bool,
        hasWindow: Bool,
        windowIsVisible: Bool,
        pauseWhenAppInactive: Bool = true
    ) -> Bool {
        guard isSlotVisible,
              !appIsHidden,
              !containerIsHiddenOrHasHiddenAncestor,
              hasWindow else {
            return true
        }
        if appIsRunning && (!windowIsVisible || (pauseWhenAppInactive && !appIsActive)) {
            return true
        }
        return false
    }

    override init() {
        let ucc = WKUserContentController()
        let webView = AlmaWKWebView(frame: .zero, userContentController: ucc)
        let container = ContainerView(frame: .zero)
        container.autoresizesSubviews = false
        webView.frame = container.bounds
        container.addSubview(webView)

        let scrollerWidth = ContainerView.overlayScrollerWidth
        let scroller = OverlayScrollerView(
            frame: CGRect(x: max(0, container.bounds.width - scrollerWidth), y: 0, width: min(scrollerWidth, container.bounds.width), height: container.bounds.height)
        )
        container.addSubview(scroller)
        container.webView = webView
        container.overlayScroller = scroller

        self.containerView = container
        self.webView = webView
        self.overlayScroller = scroller
        self.userContentController = ucc
        super.init()

        container.onWidthChanged = { [weak self] in
            self?.overlayScroller.noteContainerWidthChanged()
        }
        container.onVisibilityOrWindowChanged = { [weak self] in
            self?.handleContainerVisibilityOrWindowChanged()
        }
        installAppSuspensionObservers()
        scroller.onSeekScrollTop = { [weak self] targetY in
            self?.lastContextTurnState = nil
            self?.viewportPrewarmer.cancel()
            self?.activePrewarmKey = ""
            self?.scrollToTopOffset(targetY, animated: false)
        }
        webView.onUserScrollWheel = { [weak self] in
            self?.lastContextTurnState = nil
            self?.viewportPrewarmer.cancel()
            self?.activePrewarmKey = ""
            self?.overlayScroller.noteUserScrollActivity()
        }
        ucc.add(AlmaWeakScriptMessageHandler(self), name: Self.bridgeName)
        webView.navigationDelegate = self
        webView.contextMenuItemsForEventProvider = { [weak self] event in
            self?.buildSelectionContextMenuItems(for: event) ?? []
        }
        webView.onContextMenuClosed = { [weak self] in
            self?.lastContextTurnState = nil
        }
        webView.interceptKeyboardScrollAction = { [weak self] action in
            self?.lastContextTurnState = nil
            self?.viewportPrewarmer.cancel()
            self?.activePrewarmKey = ""
            self?.overlayScroller.noteUserScrollActivity()
            return self?.callbacks.onKeyboardScrollAction(action) ?? false
        }
        selectionCoordinator.documentHostView = webView
        selectionCoordinator.onExternalAnnotationStateChanged = { [weak self] active in
            self?.setCitationHighlight(active: active)
        }
        webView.hasCopyableMarkdownSelection = { [weak self] in
            guard let self else { return false }
            return !self.currentSelectionText.isEmpty || !self.selectionCoordinator.selectedText.isEmpty
        }
        webView.copySelectionAsMarkdownHandler = { [weak self] in
            self?.webView.copySelectionAsMarkdown()
        }
    }

    private final class ControllerDeinitBox: @unchecked Sendable {
        let ucc: WKUserContentController
        let prewarmer: AlmaWebViewportPrewarmer
        let bridgeName: String
        let observers: [NSObjectProtocol]

        init(
            ucc: WKUserContentController,
            prewarmer: AlmaWebViewportPrewarmer,
            bridgeName: String,
            observers: [NSObjectProtocol]
        ) {
            self.ucc = ucc
            self.prewarmer = prewarmer
            self.bridgeName = bridgeName
            self.observers = observers
        }

        @MainActor
        func cleanup() {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            prewarmer.cancel()
            ucc.removeScriptMessageHandler(forName: bridgeName)
        }
    }

    deinit {
        revealSafetyWorkItem?.cancel()
        pendingGeometryPatchWorkItem?.cancel()
        let box = ControllerDeinitBox(
            ucc: userContentController,
            prewarmer: viewportPrewarmer,
            bridgeName: Self.bridgeName,
            observers: [
                occlusionObserver,
                appHideObserver,
                appUnhideObserver,
                appBecomeActiveObserver,
                appResignActiveObserver,
                glassAppearanceObserver
            ].compactMap { $0 }
        )
        pendingGeometryPatchWorkItem = nil
        hasPendingGeometryPatch = false
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                box.cleanup()
            }
        } else {
            DispatchQueue.main.async {
                box.cleanup()
            }
        }
    }

    private func installAppSuspensionObservers() {
        let nc = NotificationCenter.default
        appHideObserver = nc.addObserver(forName: NSApplication.didHideNotification, object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWebSuspensionIfNeeded() }
        }
        appUnhideObserver = nc.addObserver(forName: NSApplication.didUnhideNotification, object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWebSuspensionIfNeeded() }
        }
        appBecomeActiveObserver = nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWebSuspensionIfNeeded() }
        }
        appResignActiveObserver = nc.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWebSuspensionIfNeeded() }
        }
        glassAppearanceObserver = nc.addObserver(forName: .difWindowGlassAppearanceDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWebSuspensionIfNeeded() }
        }
    }

    private func handleContainerVisibilityOrWindowChanged() {
        let currentWindow = containerView.window
        if observedWindow !== currentWindow {
            if let existing = occlusionObserver {
                NotificationCenter.default.removeObserver(existing)
                occlusionObserver = nil
            }
            observedWindow = currentWindow
            if let currentWindow {
                occlusionObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification,
                    object: currentWindow,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncWebSuspensionIfNeeded() }
                }
            }
        }
        syncWebSuspensionIfNeeded()
    }

    private func syncWebSuspensionIfNeeded(force: Bool = false) {
        let window = containerView.window
        let windowVisible: Bool
        if let window {
            windowVisible = NSApp.isRunning
                ? window.occlusionState.contains(.visible)
                : !window.isMiniaturized
        } else {
            windowVisible = false
        }
        let keepGlassActive = (window as? TitlebarWindow)?.keepActiveGlassAppearance
            ?? (Settings.shared.panelLiquidGlass && Settings.shared.keepGlassWhenInactive)
        let suspended = Self.resolveSuspendedState(
            isSlotVisible: isSlotVisible,
            appIsRunning: NSApp.isRunning,
            appIsActive: NSApp.isActive,
            appIsHidden: NSApp.isHidden,
            containerIsHiddenOrHasHiddenAncestor: containerView.isHiddenOrHasHiddenAncestor,
            hasWindow: window != nil,
            windowIsVisible: windowVisible,
            pauseWhenAppInactive: !keepGlassActive
        )
        if suspended {
            viewportPrewarmer.cancel()
            activePrewarmKey = ""
        }
        guard isShellReady else { return }
        let stateChanged = (lastSentSuspendedState != suspended)
        guard force || stateChanged else { return }
        lastSentSuspendedState = suspended
        webView.evaluateJavaScript(
            "window.__difTimeline && window.__difTimeline.setSuspended(\(suspended ? "true" : "false"));",
            completionHandler: nil
        )
        if !suspended && stateChanged {
            scheduleViewportPrewarmIfEligible()
        }
    }

    /// Maps the user-selected send animation style to the WebKit CSS class applied to newly sent `.tl-user-wrap` rows.
    static func webUserEntryClass(for style: Settings.AgentSendAnimationStyle) -> String? {
        switch style {
        case .floatSheen: "tl-user-enter-float"
        case .handoffPush: "tl-user-enter-handoff"
        case .pulseCondense: "tl-user-enter-condense"
        case .minimalFade: "tl-user-enter-minimal"
        case .off: nil
        }
    }

    /// Returns true only when a patch carries purely geometry changes (no content, scroll, or new user entry animations)
    /// and is therefore eligible for 32ms geometry coalescing.
    static func isGeometryOnlyPatch(
        threadChanged: Bool,
        themeChanged: Bool,
        orderChanged: Bool,
        upsertsEmpty: Bool,
        removalsEmpty: Bool,
        hasInitialPlacement: Bool,
        hasPostPatchScroll: Bool,
        hasActiveUserEntry: Bool,
        geometryChanged: Bool
    ) -> Bool {
        !threadChanged
            && !themeChanged
            && !orderChanged
            && upsertsEmpty
            && removalsEmpty
            && !hasInitialPlacement
            && !hasPostPatchScroll
            && !hasActiveUserEntry
            && geometryChanged
    }

    /// Returns the subset of freshly sent user turn/steer IDs that are now present in the rendered timeline
    /// and have not yet played their in-place entry animation.
    static func resolveNewUserEntryTurnIDs(
        recentSentTurnIDs: Set<UUID>,
        renderedTargetIDs: Set<UUID>,
        alreadyAnimated: Set<UUID>
    ) -> [UUID] {
        guard !recentSentTurnIDs.isEmpty else { return [] }
        return recentSentTurnIDs.filter { id in
            renderedTargetIDs.contains(id) && !alreadyAnimated.contains(id)
        }
    }

    // MARK: - Sync & Incremental Patch

    func apply(
        thread: AgentThreadRecord?,
        rows: [AlmaWebTimelineRow],
        geometry: AlmaWebTimelineGeometry,
        colorScheme: ColorScheme,
        typography: MarkdownTypographyStyle,
        liquidGlassEnabled: Bool,
        repoRootPath: String?,
        toolDisclosureMode: Settings.AgentToolDisclosureMode,
        displayStyle: Settings.AgentTimelineDisplayStyle,
        sendAnimationStyle: Settings.AgentSendAnimationStyle = Settings.shared.agentSendAnimationStyle,
        initialPlacement: TimelineInitialScrollPlacement,
        rowStateStore: AlmaTimelineRowStateStore,
        selectionPillHost: AlmaSelectionPillHost,
        snapToBottomToken: Int,
        sendScrollToken: Int,
        recentSentTurnIDs: Set<UUID> = [],
        clearSelectionToken: Int,
        isSlotVisible: Bool = true
    ) {
        let wasSlotVisible = self.isSlotVisible
        self.isSlotVisible = isSlotVisible
        if containerView.isHidden != !isSlotVisible {
            containerView.isHidden = !isSlotVisible
        }
        if !isSlotVisible {
            if let window = containerView.window,
               let responder = window.firstResponder as? NSView,
               responder === containerView || responder.isDescendant(of: containerView) {
                window.makeFirstResponder(nil)
            }
            if wasSlotVisible || activeTracePopover != nil {
                activeTracePopover?.close()
                activeTracePopover = nil
                clearSelection()
            }
        }
        self.activeThread = thread
        self.rowStateStore = rowStateStore
        self.selectionPillHost = selectionPillHost
        self.activeSendAnimationStyle = sendAnimationStyle
        self.latestRecentSentTurnIDs = recentSentTurnIDs
        if webView.navigationDelegate !== self {
            webView.navigationDelegate = self
        }
        if selectionCoordinator.documentHostView !== webView {
            selectionCoordinator.documentHostView = webView
        }
        selectionCoordinator.pillHostController = selectionPillHost
        selectionCoordinator.onAskSelection = { [weak self] q in self?.callbacks.onAskSelection(q) }
        selectionCoordinator.onCiteSelection = { [weak self] s, p, sx, c in
            guard let self else { return }
            self.callbacks.onCiteSelection(self.currentSelectionTurnID, s, p, sx, c)
        }
        selectionCoordinator.onSideChatSelection = { [weak self] q in self?.callbacks.onSideChatSelection(q) }

        if clearSelectionToken != lastAppliedClearSelectionToken {
            lastAppliedClearSelectionToken = clearSelectionToken
            clearSelection()
        }

        let threadChanged = activeThreadID != thread?.id
        let themeOrFontChanged = !hasShellLoaded
            || activeColorScheme != colorScheme
            || activeTypography != typography
            || activeLiquidGlass != liquidGlassEnabled
        let geometryChanged = activeGeometry != geometry
        let settingsChanged = activeRepoRootPath != repoRootPath
            || activeToolDisclosureMode != toolDisclosureMode
            || activeDisplayStyle != displayStyle

        activeThreadID = thread?.id
        activeRepoRootPath = repoRootPath
        activeToolDisclosureMode = toolDisclosureMode
        activeDisplayStyle = displayStyle
        activeColorScheme = colorScheme
        activeTypography = typography
        activeLiquidGlass = liquidGlassEnabled
        activeGeometry = geometry
        latestRows = rows
        overlayScroller.updateAppearance(isDark: colorScheme == .dark)
        overlayScroller.updateBottomInset(geometry.scrollerBottomInset)
        syncWebSuspensionIfNeeded()

        if !hasShellLoaded {
            hasShellLoaded = true
            activeThreadGen &+= 1
            lastContextTurnState = nil
            lastInitialPlacementWasBottom = if case .bottom = initialPlacement { true } else { false }
            lastAppliedSnapToBottomToken = snapToBottomToken
            lastAppliedSendScrollToken = sendScrollToken
            pendingInitialPlacement = initialPlacement
            armZeroFlashIfNeeded(for: initialPlacement)
            loadShellHTML()
            return
        }

        if threadChanged {
            activeThreadGen &+= 1
            lastContextTurnState = nil
            lastPatchFallbackAttemptAt = 0
            viewportPrewarmer.cancel()
            lastPrewarmedKey = ""
            activePrewarmKey = ""
            lastInitialPlacementWasBottom = if case .bottom = initialPlacement { true } else { false }
            renderedSignaturesByKey.removeAll(keepingCapacity: true)
            renderedRowSnapshotsByKey.removeAll(keepingCapacity: true)
            renderedRowOrder.removeAll(keepingCapacity: true)
            renderedTargetIDs.removeAll(keepingCapacity: true)
            animatedUserEntryTurnIDs.removeAll(keepingCapacity: true)
            pendingScrollRequest = nil
            pendingInitialPlacement = initialPlacement
            armZeroFlashIfNeeded(for: initialPlacement)
            clearSelection()
        }

        if settingsChanged {
            renderedSignaturesByKey.removeAll(keepingCapacity: true)
            renderedRowSnapshotsByKey.removeAll(keepingCapacity: true)
        }

        var forceScrollToBottom = false
        var isFromSendScroll = false
        if snapToBottomToken != lastAppliedSnapToBottomToken {
            lastAppliedSnapToBottomToken = snapToBottomToken
            forceScrollToBottom = true
        }
        if sendScrollToken != lastAppliedSendScrollToken {
            lastAppliedSendScrollToken = sendScrollToken
            forceScrollToBottom = true
            isFromSendScroll = true
        }
        if forceScrollToBottom {
            pendingScrollRequest = PendingScrollRequest(
                target: .bottom(fromSend: isFromSendScroll),
                animated: !threadChanged
            )
        }

        if !isShellReady {
            pendingPatchAfterReady = true
            return
        }

        pushPatchToWebView(
            rows: rows,
            threadChanged: threadChanged,
            themeChanged: themeOrFontChanged,
            geometryChanged: geometryChanged,
            initialPlacement: threadChanged ? initialPlacement : nil
        )
    }

    func scrollToTopAfterPatch(animated: Bool) {
        pendingScrollRequest = PendingScrollRequest(target: .top, animated: animated)
    }

    func scrollToBottom(animated: Bool) {
        lastContextTurnState = nil
        guard isShellReady else {
            pendingScrollRequest = PendingScrollRequest(target: .bottom(fromSend: false), animated: animated)
            return
        }
        pendingScrollRequest = nil
        webView.evaluateJavaScript("window.__difTimeline && window.__difTimeline.scrollToBottom(\(animated ? "true" : "false"));", completionHandler: nil)
    }

    func scrollToTurn(
        targetID: UUID,
        animated: Bool,
        centerInViewport: Bool = false,
        flashHighlight: Bool = false,
        citation: WebCitationHighlight? = nil
    ) {
        lastContextTurnState = nil
        let hasRenderedTarget = renderedTargetIDs.contains(targetID)
            || (citation.map { renderedTargetIDs.contains($0.turnID) } ?? false)
        guard isShellReady, hasRenderedTarget else {
            pendingScrollRequest = PendingScrollRequest(
                target: .turn(targetID, centerInViewport: centerInViewport, flashHighlight: flashHighlight, citation: citation),
                animated: animated
            )
            return
        }
        pendingScrollRequest = nil
        let idJSON = Self.jsonLiteral(targetID.uuidString)
        let anim = animated ? "true" : "false"
        let center = centerInViewport ? "true" : "false"
        let flash = flashHighlight ? "true" : "false"
        let citationJSON: String = {
            guard let citation,
                  let dict: [String: Any] = [
                      "turnID": citation.turnID.uuidString,
                      "snippet": citation.snippetText,
                      "prefix": citation.prefix ?? "",
                      "suffix": citation.suffix ?? "",
                  ] as [String: Any]?,
                  let data = try? JSONSerialization.data(withJSONObject: dict),
                  let raw = String(data: data, encoding: .utf8) else {
                return "null"
            }
            return raw
        }()
        let js = "window.__difTimeline && window.__difTimeline.scrollToTarget(\(idJSON), \(anim), \(center), \(flash), \(citationJSON));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func scrollToTopOffset(_ offsetY: CGFloat, animated: Bool) {
        lastContextTurnState = nil
        guard isShellReady else { return }
        let y = Double(max(0, offsetY))
        let anim = animated ? "true" : "false"
        let js = """
        if (window.__difTimeline && window.__difTimeline.markUserDetached) window.__difTimeline.markUserDetached();
        if (window.__difSmoothScrollTo) {
            window.__difSmoothScrollTo(\(y), \(anim));
        } else {
            window.scrollTo({ top: \(y), behavior: '\(animated ? "smooth" : "auto")' });
        }
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func flashHighlight(for targetID: UUID) {
        guard isShellReady else { return }
        let idJSON = Self.jsonLiteral(targetID.uuidString)
        webView.evaluateJavaScript("window.__difTimeline && window.__difTimeline.flashTarget(\(idJSON));", completionHandler: nil)
    }

    func resetEarlierBannerLoadingState() {
        guard isShellReady else { return }
        webView.evaluateJavaScript(
            "window.__difTimeline && window.__difTimeline.resetEarlierBannerLoading && window.__difTimeline.resetEarlierBannerLoading();",
            completionHandler: nil
        )
    }

    private func invalidateRenderedDiffCache() {
        renderedSignaturesByKey.removeAll(keepingCapacity: true)
        renderedRowSnapshotsByKey.removeAll(keepingCapacity: true)
        renderedRowOrder.removeAll(keepingCapacity: true)
    }

    func forceFullResync() {
        guard isShellReady else { return }
        invalidateRenderedDiffCache()
        pushPatchToWebView(
            rows: latestRows,
            threadChanged: false,
            themeChanged: false,
            geometryChanged: true,
            initialPlacement: nil,
            fullResync: true
        )
    }

    func clearSelection() {
        currentSelectionText = ""
        lastContextTurnState = nil
        selectionCoordinator.clearSelection()
        setCitationHighlight(active: false)
        webView.evaluateJavaScript("window.getSelection && window.getSelection().removeAllRanges();", completionHandler: nil)
    }

    private func setCitationHighlight(active: Bool) {
        guard isShellReady else { return }
        webView.evaluateJavaScript(
            "window.__difTimeline && window.__difTimeline.setCitationHighlight(\(active ? "true" : "false"));",
            completionHandler: nil
        )
    }

    func clearForReuseOrDismantle() {
        isSlotVisible = false
        lastSentSuspendedState = nil
        revealSafetyWorkItem?.cancel()
        revealSafetyWorkItem = nil
        if webView.alphaValue < 1 {
            webView.alphaValue = 1
        }
        pendingGeometryPatchWorkItem?.cancel()
        pendingGeometryPatchWorkItem = nil
        hasPendingGeometryPatch = false
        latestRecentSentTurnIDs.removeAll(keepingCapacity: false)
        animatedUserEntryTurnIDs.removeAll(keepingCapacity: false)
        viewportPrewarmer.cancel()
        activePrewarmKey = ""
        lastPrewarmedKey = ""
        clearSelection()
        activeTracePopover?.close()
        activeTracePopover = nil
        callbacks = Callbacks()
        rowStateStore = nil
        selectionPillHost = nil
        selectionCoordinator.onAskSelection = nil
        selectionCoordinator.onCiteSelection = nil
        selectionCoordinator.onSideChatSelection = nil
        selectionCoordinator.pillHostController = nil
        selectionCoordinator.documentHostView = nil
        activeThread = nil
        activeThreadID = nil
        activeThreadGen &+= 1
        lastContextTurnState = nil
        lastPatchFallbackAttemptAt = 0
        latestRows.removeAll(keepingCapacity: false)
        renderedSignaturesByKey.removeAll(keepingCapacity: false)
        renderedRowSnapshotsByKey.removeAll(keepingCapacity: false)
        renderedRowOrder.removeAll(keepingCapacity: false)
        renderedTargetIDs.removeAll(keepingCapacity: false)
        pendingInitialPlacement = nil
        pendingScrollRequest = nil
        pendingPatchAfterReady = false
        activeNavigation = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        if hasShellLoaded {
            webView.loadHTMLString("", baseURL: nil)
        }
        hasShellLoaded = false
        isShellReady = false
    }

    static func hasActiveTurnOrSubagent(in rows: [AlmaWebTimelineRow]) -> Bool {
        for row in rows {
            switch row.kind {
            case .turnHeader(let turn, _, _, _), .panelRunningBar(let turn, _, _, _):
                if turn.status.isActive {
                    return true
                }
            case .fallbackThinking(_, _, _, let isTurnActive, _, _),
                 .block(_, _, let isTurnActive, _, _, _),
                 .panelFallbackThinking(_, _, _, let isTurnActive, _, _),
                 .panelBlock(_, _, let isTurnActive, _, _, _, _, _),
                 .fallbackMarkdown(_, _, let isTurnActive, _):
                if isTurnActive {
                    return true
                }
            case .earlierBanner, .panelProcessFold, .emptyWaiting, .failedError, .assistantFooter, .extractedSkillCard:
                break
            }
        }
        return false
    }

    static func makeViewportPrewarmKey(
        threadID: UUID?,
        displayStyle: Settings.AgentTimelineDisplayStyle,
        liquidGlass: Bool,
        typography: MarkdownTypographyStyle,
        rows: [AlmaWebTimelineRow]
    ) -> String {
        var h = Hasher()
        h.combine(threadID)
        h.combine(displayStyle.rawValue)
        h.combine(liquidGlass)
        h.combine(typography)
        h.combine(rows.count)
        for row in rows {
            h.combine(row.rowKey)
            h.combine(row.contentSignature)
        }
        return "\(threadID?.uuidString ?? "none")|\(rows.count)|\(h.finalize())"
    }

    private func scheduleViewportPrewarmIfEligible() {
        guard isShellReady,
              hasShellLoaded,
              lastSentSuspendedState != true,
              !latestRows.isEmpty,
              containerView.window != nil,
              !Self.hasActiveTurnOrSubagent(in: latestRows) else {
            return
        }
        let key = Self.makeViewportPrewarmKey(
            threadID: activeThreadID,
            displayStyle: activeDisplayStyle,
            liquidGlass: activeLiquidGlass,
            typography: activeTypography,
            rows: latestRows
        )
        guard key != lastPrewarmedKey, key != activePrewarmKey else {
            return
        }
        activePrewarmKey = key
        let startFromBottom = lastInitialPlacementWasBottom
        viewportPrewarmer.schedule(
            from: webView,
            in: containerView,
            startFromBottom: startFromBottom,
            delaySeconds: 0.25
        ) { [weak self] in
            guard let self else { return }
            self.lastPrewarmedKey = key
            if self.activePrewarmKey == key {
                self.activePrewarmKey = ""
            }
        }
    }

    private func armZeroFlashIfNeeded(for placement: TimelineInitialScrollPlacement) {
        guard case .topOffset = placement else {
            // Also guard bottom placement on switch so it never flashes top before snapping to bottom.
            if activeThread != nil {
                revealSafetyWorkItem?.cancel()
                webView.alphaValue = 0
                let work = DispatchWorkItem { [weak self] in self?.webView.alphaValue = 1 }
                revealSafetyWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
            }
            return
        }
        revealSafetyWorkItem?.cancel()
        webView.alphaValue = 0
        let work = DispatchWorkItem { [weak self] in self?.webView.alphaValue = 1 }
        revealSafetyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    private func revealWebView() {
        revealSafetyWorkItem?.cancel()
        revealSafetyWorkItem = nil
        if webView.alphaValue < 1 {
            webView.alphaValue = 1
        }
    }

    private func pushPatchToWebView(
        rows: [AlmaWebTimelineRow],
        threadChanged: Bool,
        themeChanged: Bool,
        geometryChanged: Bool,
        initialPlacement: TimelineInitialScrollPlacement?,
        fullResync: Bool = false
    ) {
        let rebuildDOM = threadChanged || fullResync
        let newOrder = rows.map(\.rowKey)
        let newKeySet = Set(newOrder)
        let removals = rebuildDOM ? [] : renderedRowOrder.filter { !newKeySet.contains($0) }

        let mermaidStyle = activeTypography.mermaidTextStyle
        let width = activeGeometry.contentWidth
        let repoRoot = activeRepoRootPath
        let disclosure = activeToolDisclosureMode
        let store = rowStateStore

        var upserts: [[String: Any]] = []
        var nextSnapshotsByKey = rebuildDOM ? [String: RenderedRowSnapshot]() : renderedRowSnapshotsByKey
        for row in rows {
            if !rebuildDOM, renderedSignaturesByKey[row.rowKey] == row.contentSignature {
                continue
            }
            let showAll = store?.changedFilesShowAllByTurnID[row.turnID] ?? false
            let html = AlmaWebTimelineHTMLBuilder.renderRowHTML(
                row,
                repoRootPath: repoRoot,
                toolDisclosureMode: disclosure,
                displayStyle: activeDisplayStyle,
                contentWidth: width,
                mermaidTextStyle: mermaidStyle,
                rowStateStore: store,
                expandedChangedFilesAll: showAll
            )
            let snapshot = RenderedRowSnapshot(
                topSpacing: Double(row.topSpacing),
                scrollUUID: row.scrollUUID,
                html: html
            )
            if !threadChanged, nextSnapshotsByKey[row.rowKey] == snapshot {
                renderedSignaturesByKey[row.rowKey] = row.contentSignature
                continue
            }
            nextSnapshotsByKey[row.rowKey] = snapshot
            var item: [String: Any] = [
                "key": row.rowKey,
                "turnID": row.turnID.uuidString,
                "topSpacing": Double(row.topSpacing),
                "html": html,
            ]
            if let scrollUUID = row.scrollUUID {
                item["scrollUUID"] = scrollUUID.uuidString
            }
            upserts.append(item)
            renderedSignaturesByKey[row.rowKey] = row.contentSignature
        }

        if rebuildDOM {
            renderedSignaturesByKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.rowKey, $0.contentSignature) })
            renderedRowSnapshotsByKey = nextSnapshotsByKey
        } else {
            for rem in removals {
                renderedSignaturesByKey.removeValue(forKey: rem)
                nextSnapshotsByKey.removeValue(forKey: rem)
            }
            renderedRowSnapshotsByKey = nextSnapshotsByKey
        }
        let orderChanged = rebuildDOM || (renderedRowOrder != newOrder)
        renderedRowOrder = newOrder
        var nextTargetIDs = Set<UUID>()
        nextTargetIDs.reserveCapacity(rows.count)
        for row in rows {
            nextTargetIDs.insert(row.turnID)
            if let scrollUUID = row.scrollUUID {
                nextTargetIDs.insert(scrollUUID)
            }
        }
        renderedTargetIDs = nextTargetIDs

        var postPatchScrollPayload: [String: Any]? = nil
        if let req = pendingScrollRequest {
            switch req.target {
            case .top:
                postPatchScrollPayload = [
                    "mode": "top",
                    "animated": req.animated,
                ]
                pendingScrollRequest = nil
            case .bottom(let fromSend):
                var payload: [String: Any] = [
                    "mode": "bottom",
                    "animated": req.animated,
                ]
                if fromSend {
                    payload["fromSend"] = true
                }
                postPatchScrollPayload = payload
                pendingScrollRequest = nil
            case .turn(let targetID, let centerInViewport, let flashHighlight, let citation):
                let canScrollNow = nextTargetIDs.contains(targetID)
                    || (citation.map { nextTargetIDs.contains($0.turnID) } ?? false)
                if canScrollNow {
                    var payload: [String: Any] = [
                        "mode": "turn",
                        "targetID": targetID.uuidString,
                        "animated": req.animated,
                        "center": centerInViewport,
                        "flash": flashHighlight,
                    ]
                    if let citation {
                        payload["citation"] = [
                            "turnID": citation.turnID.uuidString,
                            "snippet": citation.snippetText,
                            "prefix": citation.prefix ?? "",
                            "suffix": citation.suffix ?? "",
                        ]
                    }
                    postPatchScrollPayload = payload
                    pendingScrollRequest = nil
                }
            }
        }

        let newUserEntryIDs = Self.resolveNewUserEntryTurnIDs(
            recentSentTurnIDs: latestRecentSentTurnIDs,
            renderedTargetIDs: nextTargetIDs,
            alreadyAnimated: animatedUserEntryTurnIDs
        )
        let activeEntryIDsForPatch = activeSendAnimationStyle == .off ? [] : newUserEntryIDs

        guard threadChanged || themeChanged || geometryChanged || orderChanged || !upserts.isEmpty || !removals.isEmpty || initialPlacement != nil || postPatchScrollPayload != nil || !activeEntryIDsForPatch.isEmpty else {
            if !newUserEntryIDs.isEmpty {
                animatedUserEntryTurnIDs.formUnion(newUserEntryIDs)
            }
            revealWebView()
            return
        }

        let isGeometryOnlyUpdate = Self.isGeometryOnlyPatch(
            threadChanged: threadChanged,
            themeChanged: themeChanged,
            orderChanged: orderChanged,
            upsertsEmpty: upserts.isEmpty,
            removalsEmpty: removals.isEmpty,
            hasInitialPlacement: initialPlacement != nil,
            hasPostPatchScroll: postPatchScrollPayload != nil,
            hasActiveUserEntry: !activeEntryIDsForPatch.isEmpty,
            geometryChanged: geometryChanged
        )
        let hasAnimatedBottomInsetChange = activeGeometry.bottomInsetAnimationToken != lastSentBottomInsetAnimationToken

        if isGeometryOnlyUpdate && !hasAnimatedBottomInsetChange {
            let now = CACurrentMediaTime()
            if (now - lastGeometryPatchSentAt) < 0.032 {
                pendingGeometryPatchWorkItem?.cancel()
                hasPendingGeometryPatch = true
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.isShellReady else { return }
                    self.pendingGeometryPatchWorkItem = nil
                    self.pushPatchToWebView(
                        rows: self.latestRows,
                        threadChanged: false,
                        themeChanged: false,
                        geometryChanged: true,
                        initialPlacement: nil
                    )
                }
                pendingGeometryPatchWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.032, execute: work)
                return
            }
        } else {
            pendingGeometryPatchWorkItem?.cancel()
            pendingGeometryPatchWorkItem = nil
        }

        if !newUserEntryIDs.isEmpty {
            animatedUserEntryTurnIDs.formUnion(newUserEntryIDs)
        }

        var patch: [String: Any] = [
            "threadID": activeThreadID?.uuidString ?? "",
            "threadGen": activeThreadGen,
            "threadChanged": threadChanged,
            "fullResync": fullResync,
            "orderChanged": orderChanged,
            "displayStyle": activeDisplayStyle.rawValue,
            "order": newOrder,
            "upserts": upserts,
            "removals": removals,
        ]
        if let postPatchScrollPayload {
            patch["postPatchScroll"] = postPatchScrollPayload
        }
        if !activeEntryIDsForPatch.isEmpty, let entryClass = Self.webUserEntryClass(for: activeSendAnimationStyle) {
            patch["animateUserEntryIDs"] = activeEntryIDsForPatch.map(\.uuidString)
            patch["animateUserEntryClass"] = entryClass
        }
        if themeChanged {
            patch["themeCSS"] = AlmaWebThemeCSS.dynamicThemeVariablesCSS(
                isDark: activeColorScheme == .dark,
                typography: activeTypography,
                liquidGlassEnabled: activeLiquidGlass
            )
        }
        if geometryChanged || threadChanged || hasPendingGeometryPatch {
            lastGeometryPatchSentAt = CACurrentMediaTime()
            lastSentBottomInsetAnimationToken = activeGeometry.bottomInsetAnimationToken
            hasPendingGeometryPatch = false
            let safeBottomInsetAnimDurationMs = activeGeometry.bottomInsetAnimationDurationMs.isFinite
                ? max(0, activeGeometry.bottomInsetAnimationDurationMs)
                : 0
            patch["geometry"] = [
                "columnOriginX": Double(activeGeometry.columnOriginX),
                "contentWidth": Double(activeGeometry.contentWidth),
                "topPadding": Double(activeGeometry.topPadding),
                "bottomSpacerHeight": Double(activeGeometry.bottomSpacerHeight),
                "modeMaxContentWidth": Double(activeGeometry.modeMaxContentWidth),
                "fixedHorizontalPadding": Double(activeGeometry.fixedHorizontalPadding),
                "baseLeadingInset": Double(activeGeometry.baseLeadingInset),
                "baseTrailingInset": Double(activeGeometry.baseTrailingInset),
                "bottomInsetAnimationToken": activeGeometry.bottomInsetAnimationToken,
                "bottomInsetAnimationDurationMs": safeBottomInsetAnimDurationMs,
                "scrollerBottomInset": Double(activeGeometry.scrollerBottomInset),
            ]
        }
        if let initialPlacement {
            switch initialPlacement {
            case .bottom:
                patch["initialPlacement"] = ["mode": "bottom"]
            case .topOffset(let y):
                patch["initialPlacement"] = ["mode": "topOffset", "offsetY": Double(max(0, y))]
            }
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: patch),
              let jsonString = String(data: jsonData, encoding: .utf8) else {
            webTimelineLogger.error(
                "Failed to serialize web timeline patch (threadChanged=\(threadChanged), fullResync=\(fullResync), upserts=\(upserts.count), removals=\(removals.count), order=\(newOrder.count))"
            )
            invalidateRenderedDiffCache()
            resetEarlierBannerLoadingState()
            revealWebView()
            return
        }
        let contentChangedForPrewarm = rebuildDOM || themeChanged || orderChanged || !upserts.isEmpty || !removals.isEmpty
        if contentChangedForPrewarm {
            viewportPrewarmer.cancel()
            activePrewarmKey = ""
        }
        let expectedThreadID = activeThreadID
        let upsertCount = upserts.count
        let removalCount = removals.count
        let orderCount = newOrder.count
        webView.evaluateJavaScript("window.__difTimeline && window.__difTimeline.applyPatch(\(jsonString));") { [weak self] result, error in
            guard let self else { return }
            self.revealWebView()
            var jsErrorMessage: String? = nil
            if let error {
                jsErrorMessage = error.localizedDescription
            } else if let dict = result as? [String: Any], (dict["ok"] as? Bool) == false {
                jsErrorMessage = (dict["error"] as? String) ?? "unknown applyPatch error"
            }
            if let jsErrorMessage {
                webTimelineLogger.error(
                    "applyPatch failed (thread=\(expectedThreadID?.uuidString ?? "nil", privacy: .public), threadChanged=\(threadChanged), fullResync=\(fullResync), upserts=\(upsertCount), removals=\(removalCount), order=\(orderCount)): \(jsErrorMessage, privacy: .public)"
                )
                if self.activeThreadID == expectedThreadID {
                    self.invalidateRenderedDiffCache()
                    self.resetEarlierBannerLoadingState()
                    let now = CACurrentMediaTime()
                    if !rebuildDOM, (now - self.lastPatchFallbackAttemptAt) >= 2.0 {
                        self.lastPatchFallbackAttemptAt = now
                        webTimelineLogger.notice("Retrying with full timeline resync after incremental patch failure")
                        self.forceFullResync()
                    }
                }
                return
            }
            if contentChangedForPrewarm || self.lastPrewarmedKey.isEmpty {
                self.scheduleViewportPrewarmIfEligible()
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, let activeNavigation, navigation === activeNavigation else { return }
        self.activeNavigation = nil
        isShellReady = true
        lastSentSuspendedState = nil
        syncWebSuspensionIfNeeded(force: true)
        let placement = pendingInitialPlacement ?? .bottom
        pendingInitialPlacement = nil
        pendingPatchAfterReady = false
        pushPatchToWebView(
            rows: latestRows,
            threadChanged: true,
            themeChanged: true,
            geometryChanged: true,
            initialPlacement: placement
        )
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard navigationAction.navigationType == .linkActivated,
              let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let result = callbacks.onOpenURL(url)
        if String(describing: result).contains("systemAction") {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(.cancel)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.bridgeName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "scrollMetrics":
            let offsetY = CGFloat((body["scrollTop"] as? NSNumber)?.doubleValue ?? 0)
            let scrollH = CGFloat((body["scrollHeight"] as? NSNumber)?.doubleValue ?? 0)
            let clientH = CGFloat((body["clientHeight"] as? NSNumber)?.doubleValue ?? 0)
            let isNearBottom = (body["isNearBottom"] as? Bool) ?? true
            let userDetached = (body["userDetached"] as? Bool) ?? false
            let isUserScroll = (body["isUserScroll"] as? Bool) ?? false
            if isUserScroll {
                lastContextTurnState = nil
            }
            let activeTurnID = (body["activeTurnID"] as? String).flatMap(UUID.init(uuidString:))
            overlayScroller.updateMetrics(
                scrollTop: offsetY,
                scrollHeight: scrollH,
                clientHeight: clientH,
                isUserScroll: isUserScroll
            )
            callbacks.onScrollMetricsChanged(offsetY, scrollH, clientH, isNearBottom, userDetached, activeTurnID)

        case "programmaticScroll":
            let active = (body["active"] as? Bool) ?? false
            if active {
                viewportPrewarmer.cancel()
                activePrewarmKey = ""
            }
            callbacks.onProgrammaticScrollStateChanged(active)

        case "selection":
            handleSelectionBridgePayload(body)

        case "context-turn":
            let turnStr = (body["turnID"] as? String) ?? (body["turnId"] as? String)
            if let turnStr, !turnStr.isEmpty, let turnID = UUID(uuidString: turnStr) {
                let payloadThreadID = (body["threadID"] as? String).flatMap { $0.isEmpty ? nil : UUID(uuidString: $0) }
                let payloadThreadGen = (body["threadGen"] as? NSNumber)?.intValue
                let clientPoint: CGPoint? = {
                    if let x = (body["clientX"] as? NSNumber)?.doubleValue,
                       let y = (body["clientY"] as? NSNumber)?.doubleValue {
                        return CGPoint(x: x, y: y)
                    }
                    return nil
                }()
                if let payloadThreadID, payloadThreadID != activeThreadID {
                    lastContextTurnState = nil
                } else if let payloadThreadGen, payloadThreadGen != activeThreadGen {
                    lastContextTurnState = nil
                } else {
                    lastContextTurnState = ContextTurnState(
                        turnID: turnID,
                        threadID: payloadThreadID ?? activeThreadID,
                        threadGen: payloadThreadGen,
                        clientPoint: clientPoint,
                        receivedAt: CACurrentMediaTime()
                    )
                }
            } else {
                lastContextTurnState = nil
            }

        case "copyText":
            if let text = body["text"] as? String, !text.isEmpty {
                AgentSnapshotClipboard.copyText(text)
            }

        case "openLink":
            if let raw = body["url"] as? String, !raw.isEmpty,
               let url = URL(string: raw)
                ?? raw.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)) {
                let result = callbacks.onOpenURL(url)
                if String(describing: result).contains("systemAction") {
                    NSWorkspace.shared.open(url)
                }
            }

        case "action":
            handleTimelineAction(body)

        case "timelineError":
            let stage = (body["stage"] as? String) ?? "unknown"
            let message = (body["message"] as? String) ?? ""
            webTimelineLogger.error("Web timeline JS error [\(stage, privacy: .public)]: \(message, privacy: .public)")

        default:
            break
        }
    }

    private func handleTimelineAction(_ body: [String: Any]) {
        guard let action = body["action"] as? String else { return }
        switch action {
        case "load-earlier":
            webTimelineLogger.info("Action load-earlier received (thread=\(self.activeThreadID?.uuidString ?? "nil", privacy: .public), renderedRows=\(self.renderedRowOrder.count))")
            callbacks.onLoadEarlierTurns()
        case "load-all":
            webTimelineLogger.info("Action load-all received (thread=\(self.activeThreadID?.uuidString ?? "nil", privacy: .public), renderedRows=\(self.renderedRowOrder.count))")
            callbacks.onLoadAllTurns()

        case "preview-image":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let attStr = body["attID"] as? String, let attID = UUID(uuidString: attStr) {
                callbacks.onPreviewImage(turnID, attID)
            }

        case "copy-user":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let turn = findTurnOrSteerContent(id: turnID) {
                let extracted = AlmaUserBubbleBlock.extractBubbleContent(
                    from: turn.text,
                    fullPrompt: turn.fullPrompt,
                    hasAttachments: !turn.attachments.isEmpty
                )
                AgentSnapshotClipboard.copyUserMessage(text: extracted.plainBody, attachments: turn.attachments)
            }

        case "user-rollback-menu":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let pt = anchorPointFromBody(body) {
                presentUserRollbackMenu(for: turnID, at: pt)
            }

        case "open-citation":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let idx = (body["idx"] as? NSNumber)?.intValue {
                callbacks.onOpenCitation(turnID, idx)
            }

        case "open-thread-ref":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let idx = (body["idx"] as? NSNumber)?.intValue {
                callbacks.onOpenThreadReference(turnID, idx)
            }

        case "open-session-ref":
            if let sidStr = body["sessionID"] as? String, let sid = UUID(uuidString: sidStr) {
                callbacks.onOpenSessionReference(sid)
            }

        case "open-quoted-code":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let idx = (body["idx"] as? NSNumber)?.intValue {
                callbacks.onOpenQuotedCodeLocation(turnID, idx)
            }

        case "toggle-user-long":
            if let key = body["key"] as? String, let expanded = body["expanded"] as? Bool {
                var st = rowStateStore?.userBubbleStatesByKey[key] ?? AlmaTimelineRowStateStore.UserBubbleState()
                st.isLongTextExpanded = expanded
                rowStateStore?.userBubbleStatesByKey[key] = st
            }

        case "toggle-full-prompt":
            if let key = body["key"] as? String, let expanded = body["expanded"] as? Bool {
                var st = rowStateStore?.userBubbleStatesByKey[key] ?? AlmaTimelineRowStateStore.UserBubbleState()
                st.showFullPrompt = expanded
                rowStateStore?.userBubbleStatesByKey[key] = st
            }

        case "persist-activity":
            if let clusterID = body["clusterID"] as? String {
                var st = rowStateStore?.activityStatesByClusterID[clusterID] ?? AlmaTimelineRowStateStore.ActivityClusterState()
                if let show = body["showTimeline"] as? Bool { st.showTimelineView = show }
                if let userInt = body["userInteracted"] as? Bool { st.userInteracted = userInt }
                if let collapsed = body["userCollapsedDuringHold"] as? Bool { st.userCollapsedDuringHold = collapsed }
                if body["selectedPhaseIdx"] is NSNull {
                    st.selectedPhaseIndex = nil
                } else if let idx = (body["selectedPhaseIdx"] as? NSNumber)?.intValue {
                    st.selectedPhaseIndex = idx
                }
                if let toolID = body["toolID"] as? String, let toolOpen = body["toolOpen"] as? Bool {
                    st.toggledToolIDs[toolID] = toolOpen
                }
                rowStateStore?.activityStatesByClusterID[clusterID] = st
            }

        case "toggle-panel-activity":
            if let panelID = body["panelID"] as? String, let expanded = body["expanded"] as? Bool {
                rowStateStore?.panelActivityExpandedByID[panelID] = expanded
            }

        case "toggle-panel-thinking":
            if let panelID = body["panelID"] as? String, let expanded = body["expanded"] as? Bool {
                rowStateStore?.panelThinkingExpandedByID[panelID] = expanded
            }

        case "toggle-panel-tool":
            if let panelID = body["panelID"] as? String, let expanded = body["expanded"] as? Bool {
                rowStateStore?.panelToolExpandedByID[panelID] = expanded
            }

        case "toggle-panel-tool-output":
            if let panelID = body["panelID"] as? String, let expanded = body["expanded"] as? Bool {
                rowStateStore?.panelToolShowOutputByID[panelID] = expanded
            }

        case "preview-subagent-session":
            if let subID = body["subagentID"] as? String {
                callbacks.onPreviewSubagentSession(subID)
            }

        case "preview-subagent-result":
            if let subID = body["subagentID"] as? String {
                callbacks.onPreviewSubagentResult(subID)
            }

        case "resolve-request":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let reqID = body["requestID"] as? String,
               let decision = body["decision"] as? String {
                callbacks.onResolveRuntimeRequest(turnID, reqID, decision)
            }

        case "toggle-runtime-request":
            if let reqID = body["requestID"] as? String, let expanded = body["expanded"] as? Bool {
                rowStateStore?.runtimeRequestExpandedByID[reqID] = expanded
            }

        case "toggle-changed-files":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr) {
                callbacks.onToggleChangedFiles(turnID, body["expanded"] as? Bool)
            }

        case "toggle-changed-files-all":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr) {
                let current = rowStateStore?.changedFilesShowAllByTurnID[turnID] ?? false
                rowStateStore?.changedFilesShowAllByTurnID[turnID] = !current
                renderedSignaturesByKey.removeValue(forKey: "ftr-\(turnID.uuidString)")
                if isShellReady {
                    pushPatchToWebView(
                        rows: latestRows,
                        threadChanged: false,
                        themeChanged: false,
                        geometryChanged: false,
                        initialPlacement: nil
                    )
                }
            }

        case "open-changed-file":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let path = body["path"] as? String {
                callbacks.onOpenChangedFileDiff(turnID, path)
            }

        case "copy-reply-menu":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr),
               let pt = anchorPointFromBody(body) {
                presentReplyCopyMenu(for: turnID, at: pt)
            }

        case "quote-reply":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr) {
                callbacks.onQuoteTurnReply(turnID)
            }

        case "sidechat-reply":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr) {
                callbacks.onSideChatTurnReply(turnID)
            }

        case "fork-turn":
            if let turnStr = body["turnID"] as? String,
               let turnID = UUID(uuidString: turnStr),
               canForkTurn(turnID) {
                callbacks.onForkTurn?(turnID)
            }

        case "force-reconnect-run":
            if let turnStr = body["turnID"] as? String,
               let turnID = UUID(uuidString: turnStr) {
                callbacks.onForceReconnectRun?(turnID)
            }

        case "skill-save":
            if let turnStr = body["turnID"] as? String,
               let turnID = UUID(uuidString: turnStr) {
                callbacks.onSaveExtractedSkill?(turnID)
            }

        case "skill-dismiss":
            if let turnStr = body["turnID"] as? String,
               let turnID = UUID(uuidString: turnStr) {
                callbacks.onDismissExtractedSkill?(turnID)
            }

        case "skill-reveal":
            if let path = body["path"] as? String, !path.isEmpty {
                callbacks.onRevealExtractedSkill?(path)
            }

        case "show-trace":
            if let turnStr = body["turnID"] as? String, let turnID = UUID(uuidString: turnStr) {
                if let rect = anchorRectFromBody(body) {
                    presentTracePopover(for: turnID, at: rect)
                } else if let pt = anchorPointFromBody(body) {
                    presentTracePopover(for: turnID, at: NSRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2))
                }
            }

        case "open-code-browser":
            if let code = body["code"] as? String, !code.isEmpty {
                let lang = body["lang"] as? String ?? "html"
                let ext = lang == "svg" ? "svg" : "html"
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("diffcode-snippet-\(UUID().uuidString).\(ext)")
                try? code.write(to: url, atomically: true, encoding: .utf8)
                NSWorkspace.shared.open(url)
            }

        case "open-mermaid-browser":
            if let code = body["code"] as? String, !code.isEmpty {
                let isDark = activeColorScheme == .dark
                let html = """
                <!DOCTYPE html><html><head><meta charset="utf-8"><title>Mermaid Preview</title>
                <style>body{margin:24px;background:\(isDark ? "#1E1F22" : "#FFFFFF");color:\(isDark ? "#DFE1E5" : "#1F2329");font-family:-apple-system,sans-serif;display:flex;justify-content:center;}</style>
                </head><body><pre class="mermaid">\(AlmaWebMarkdownRenderer.escapeHTML(code))</pre>
                <script type="module">import mermaid from 'https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs';mermaid.initialize({startOnLoad:true,theme:'\(isDark ? "dark" : "default")'});</script>
                </body></html>
                """
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("diffcode-mermaid-\(UUID().uuidString).html")
                try? html.write(to: url, atomically: true, encoding: .utf8)
                NSWorkspace.shared.open(url)
            }

        case "copy-table-menu":
            if let payload = body["payload"] as? String,
               let pt = anchorPointFromBody(body) {
                AlmaWebCopyMenuHelper.presentTableCopyMenu(
                    payloadJSON: payload,
                    repoRootPath: activeRepoRootPath,
                    fontSize: activeTypography.baseFontSize,
                    colorScheme: activeColorScheme,
                    webView: webView,
                    anchorPoint: pt,
                    menuID: body["menuID"] as? String
                )
            }

        case "copy-mermaid-menu":
            if let code = body["code"] as? String,
               let pt = anchorPointFromBody(body) {
                AlmaWebCopyMenuHelper.presentMermaidCopyMenu(
                    source: code,
                    colorScheme: activeColorScheme,
                    webView: webView,
                    anchorPoint: pt,
                    menuID: body["menuID"] as? String
                )
            }

        default:
            break
        }
    }

    // MARK: - Native AppKit Popups & Context Menus

    func handleSelectionBridgePayload(_ body: [String: Any]) {
        let text = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if selectionCoordinator.isAnnotatingCitation {
            // Keep the open citation annotation card alive when WebKit loses focus to the annotation editor
            // or fires selectionchange during a streaming DOM patch.
            return
        }
        currentSelectionText = text
        guard !text.isEmpty,
              let rectDict = body["rect"] as? [String: Any],
              let x = (rectDict["x"] as? NSNumber)?.doubleValue,
              let y = (rectDict["y"] as? NSNumber)?.doubleValue,
              let w = (rectDict["width"] as? NSNumber)?.doubleValue,
              let h = (rectDict["height"] as? NSNumber)?.doubleValue else {
            currentSelectionTurnID = nil
            selectionCoordinator.clearExternalCustomSelectionIfActive(from: webView)
            return
        }
        currentSelectionTurnID = (body["turnID"] as? String).flatMap(UUID.init(uuidString:))
        let prefix = (body["prefix"] as? String).flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let suffix = (body["suffix"] as? String).flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let viewportRect = CGRect(x: x, y: y, width: max(1, w), height: max(1, h))
        let localRect: CGRect = webView.isFlipped
            ? viewportRect
            : CGRect(
                x: viewportRect.minX,
                y: webView.bounds.height - viewportRect.maxY,
                width: viewportRect.width,
                height: viewportRect.height
            )
        selectionCoordinator.updateExternalCustomSelection(
            text: text,
            localRect: localRect,
            from: webView,
            prefix: prefix,
            suffix: suffix,
            onCopyAsMarkdown: { [weak self] completion in
                guard let self else {
                    completion(false)
                    return
                }
                self.webView.copySelectionAsMarkdown(completion: completion)
            }
        ) { [weak self] in
            self?.webView.evaluateJavaScript("window.getSelection && window.getSelection().removeAllRanges();", completionHandler: nil)
        }
    }

    private func anchorPointFromBody(_ body: [String: Any]) -> NSPoint? {
        guard let x = (body["x"] as? NSNumber)?.doubleValue,
              let y = (body["y"] as? NSNumber)?.doubleValue else { return nil }
        let flippedY = webView.isFlipped ? CGFloat(y) : (webView.bounds.height - CGFloat(y))
        return NSPoint(x: CGFloat(x), y: flippedY)
    }

    func anchorRectFromBody(_ body: [String: Any]) -> NSRect? {
        guard let x = (body["x"] as? NSNumber)?.doubleValue,
              let top = (body["rectTop"] as? NSNumber)?.doubleValue,
              let w = (body["rectWidth"] as? NSNumber)?.doubleValue,
              let h = (body["rectHeight"] as? NSNumber)?.doubleValue else {
            return nil
        }
        let width = max(2, CGFloat(w))
        let height = max(2, CGFloat(h))
        let y = webView.isFlipped ? CGFloat(top) : (webView.bounds.height - CGFloat(top) - height)
        return NSRect(x: CGFloat(x), y: y, width: width, height: height)
    }

    private func findTurnOrSteerContent(id: UUID) -> (text: String, fullPrompt: String?, attachments: [ChatAttachment])? {
        guard let turns = activeThread?.turns else { return nil }
        for t in turns {
            if t.id == id {
                return (t.userMessage, t.fullPrompt, t.attachments)
            }
            for item in t.items where item.id == id {
                if case let .userSteerMessage(txt, full, atts, _) = item.kind {
                    return (txt, full, atts)
                }
            }
        }
        return nil
    }

    private func presentUserRollbackMenu(for turnID: UUID, at point: NSPoint) {
        guard let thread = activeThread,
              let turnIdx = thread.turns.firstIndex(where: { $0.id == turnID }) else { return }
        let canRollbackFiles = thread.canRollbackFiles(atTurnIndex: turnIdx)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let rewindItem = NSMenuItem(title: L("Rewind Conversation", "回滚会话"), action: #selector(menuRewind(_:)), keyEquivalent: "")
        rewindItem.target = self
        rewindItem.representedObject = turnID
        rewindItem.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)
        menu.addItem(rewindItem)

        menu.addItem(.separator())

        let filesOnly = NSMenuItem(title: L("Rollback Files…", "回滚文件…"), action: #selector(menuRollbackFilesOnly(_:)), keyEquivalent: "")
        filesOnly.target = self
        filesOnly.representedObject = turnID
        filesOnly.isEnabled = canRollbackFiles
        filesOnly.image = NSImage(systemSymbolName: "doc.badge.arrow.up", accessibilityDescription: nil)
        menu.addItem(filesOnly)

        let filesAndConv = NSMenuItem(title: L("Rollback Files & Conversation…", "回滚文件和会话…"), action: #selector(menuRollbackFilesAndConv(_:)), keyEquivalent: "")
        filesAndConv.target = self
        filesAndConv.representedObject = turnID
        filesAndConv.isEnabled = canRollbackFiles
        filesAndConv.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle", accessibilityDescription: nil)
        menu.addItem(filesAndConv)

        menu.popUp(positioning: nil, at: point, in: webView)
    }

    @objc private func menuRewind(_ sender: NSMenuItem) {
        if let turnID = sender.representedObject as? UUID {
            callbacks.onRewindTurn(turnID)
        }
    }

    @objc private func menuRollbackFilesOnly(_ sender: NSMenuItem) {
        if let turnID = sender.representedObject as? UUID {
            callbacks.onRollbackFiles(turnID, false)
        }
    }

    @objc private func menuRollbackFilesAndConv(_ sender: NSMenuItem) {
        if let turnID = sender.representedObject as? UUID {
            callbacks.onRollbackFiles(turnID, true)
        }
    }

    private func presentReplyCopyMenu(for turnID: UUID, at point: NSPoint) {
        guard let turn = activeThread?.turns.first(where: { $0.id == turnID }) else { return }
        let menu = NSMenu()

        let copyReply = NSMenuItem(title: L("Copy Original (Reply)", "复制回复原内容"), action: #selector(menuCopyReplyText(_:)), keyEquivalent: "")
        copyReply.target = self
        copyReply.representedObject = turnID
        copyReply.image = NSImage(systemSymbolName: "doc.on.text", accessibilityDescription: nil)
        menu.addItem(copyReply)

        let copyTurn = NSMenuItem(title: L("Copy Whole Turn (Original)", "复制整轮对话原内容"), action: #selector(menuCopyTurnText(_:)), keyEquivalent: "")
        copyTurn.target = self
        copyTurn.representedObject = turnID
        copyTurn.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(copyTurn)

        menu.addItem(.separator())

        let copyReplyImg = NSMenuItem(title: L("Copy Reply as Image", "复制回复为图片"), action: #selector(menuCopyReplyImage(_:)), keyEquivalent: "")
        copyReplyImg.target = self
        copyReplyImg.representedObject = turnID
        copyReplyImg.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        menu.addItem(copyReplyImg)

        let copyTurnImg = NSMenuItem(title: L("Copy Whole Turn as Image", "复制整轮对话为图片"), action: #selector(menuCopyTurnImage(_:)), keyEquivalent: "")
        copyTurnImg.target = self
        copyTurnImg.representedObject = turnID
        copyTurnImg.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: nil)
        menu.addItem(copyTurnImg)

        let _ = turn
        menu.popUp(positioning: nil, at: point, in: webView)
    }

    private func assistantPlainText(for turn: AgentTurnRecord) -> String {
        let structured = turn.items.compactMap { item -> String? in
            if case .markdown(let text) = item.kind {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }.joined(separator: "\n\n")
        if !structured.isEmpty { return structured }
        return turn.assistantMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @objc private func menuCopyReplyText(_ sender: NSMenuItem) {
        guard let turnID = sender.representedObject as? UUID,
              let turn = activeThread?.turns.first(where: { $0.id == turnID }) else { return }
        AgentSnapshotClipboard.copyText(assistantPlainText(for: turn))
    }

    @objc private func menuCopyTurnText(_ sender: NSMenuItem) {
        guard let turnID = sender.representedObject as? UUID,
              let turn = activeThread?.turns.first(where: { $0.id == turnID }) else { return }
        let reply = assistantPlainText(for: turn)
        let combined = turn.userMessage.isEmpty ? reply : "User:\n\(turn.userMessage)\n\nAssistant:\n\(reply)"
        AgentSnapshotClipboard.copyText(combined)
    }

    @objc private func menuCopyReplyImage(_ sender: NSMenuItem) {
        guard let turnID = sender.representedObject as? UUID,
              let turn = activeThread?.turns.first(where: { $0.id == turnID }) else { return }
        let snapshot = AlmaAssistantReplySnapshotView(
            markdown: assistantPlainText(for: turn),
            repoRootPath: activeRepoRootPath
        )
        _ = AgentSnapshotClipboard.copyViewAsImage(snapshot, fixedWidth: 740, colorScheme: activeColorScheme)
    }

    @objc private func menuCopyTurnImage(_ sender: NSMenuItem) {
        guard let turnID = sender.representedObject as? UUID,
              let idx = activeThread?.turns.firstIndex(where: { $0.id == turnID }),
              let turn = activeThread?.turns[idx] else { return }
        let snapshot = AlmaTurnSnapshotView(
            userMessage: turn.userMessage,
            assistantMarkdown: assistantPlainText(for: turn),
            turnNumber: idx + 1,
            startedAt: turn.startedAt,
            repoRootPath: activeRepoRootPath
        )
        _ = AgentSnapshotClipboard.copyViewAsImage(snapshot, fixedWidth: 760, colorScheme: activeColorScheme)
    }

    private func presentTracePopover(for turnID: UUID, at anchorRect: NSRect) {
        guard let turn = activeThread?.turns.first(where: { $0.id == turnID }),
              let trace = turn.trace else { return }
        activeTracePopover?.close()
        let view = AlmaWebTracePopoverView(trace: trace, finishedAt: turn.finishedAt)
            .fixedSize()
            .environment(\.colorScheme, activeColorScheme)
        let hc = NSHostingController(rootView: view)
        hc.view.layoutSubtreeIfNeeded()
        let fitting = hc.view.fittingSize
        let contentSize = NSSize(
            width: max(210, ceil(fitting.width)),
            height: max(40, ceil(fitting.height))
        )
        hc.preferredContentSize = contentSize
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentSize = contentSize
        pop.contentViewController = hc
        activeTracePopover = pop
        let preferredEdge: NSRectEdge = webView.isFlipped ? .maxY : .minY
        pop.show(relativeTo: anchorRect, of: webView, preferredEdge: preferredEdge)
    }

    private func canForkTurn(_ turnID: UUID) -> Bool {
        guard callbacks.onForkTurn != nil else { return false }
        guard let turn = activeThread?.turns.first(where: { $0.id == turnID }),
              turn.status == .completed else {
            return false
        }
        return latestRows.contains { row in
            if case let .assistantFooter(footerTurn, _, _, _, _, canFork) = row.kind {
                return footerTurn.id == turnID && canFork && footerTurn.status == .completed
            }
            return false
        }
    }

    private func isContextTurnPointConsistent(_ clientPoint: CGPoint, with event: NSEvent?) -> Bool {
        guard let event,
              event.window === webView.window,
              [.rightMouseDown, .rightMouseUp, .leftMouseDown, .leftMouseUp].contains(event.type) else {
            return true
        }
        let localPt = webView.convert(event.locationInWindow, from: nil)
        let viewportY = webView.isFlipped ? localPt.y : (webView.bounds.height - localPt.y)
        return hypot(localPt.x - clientPoint.x, viewportY - clientPoint.y) <= 64
    }

    private func buildSelectionContextMenuItems(for event: NSEvent? = nil) -> [NSMenuItem] {
        let contextState = lastContextTurnState
        lastContextTurnState = nil

        var items: [NSMenuItem] = []
        if !currentSelectionText.isEmpty, !selectionCoordinator.selectedText.isEmpty {
            let citeItem = NSMenuItem(title: L("Cite & Ask", "引用提问"), action: #selector(menuCiteSelection(_:)), keyEquivalent: "")
            citeItem.target = self
            citeItem.image = NSImage(systemSymbolName: "quote.bubble", accessibilityDescription: nil)
            items.append(citeItem)

            let sideItem = NSMenuItem(title: L("Side Chat", "旁聊"), action: #selector(menuSideChatSelection(_:)), keyEquivalent: "")
            sideItem.target = self
            sideItem.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)
            items.append(sideItem)
        }

        if let contextState,
           contextState.threadID == activeThreadID,
           (contextState.threadGen == nil || contextState.threadGen == activeThreadGen),
           (CACurrentMediaTime() - contextState.receivedAt) <= 1.5,
           (contextState.clientPoint.map { isContextTurnPointConsistent($0, with: event) } ?? true),
           canForkTurn(contextState.turnID) {
            if !items.isEmpty {
                items.append(.separator())
            }
            let forkItem = NSMenuItem(
                title: L("Fork from this response", "从此处分叉"),
                action: #selector(menuForkFromTurn(_:)),
                keyEquivalent: ""
            )
            forkItem.target = self
            forkItem.representedObject = contextState.turnID
            forkItem.image = NSImage(systemSymbolName: "arrow.branch", accessibilityDescription: nil)
            items.append(forkItem)
        }
        return items
    }

    @objc private func menuForkFromTurn(_ sender: NSMenuItem) {
        if let turnID = sender.representedObject as? UUID,
           canForkTurn(turnID) {
            callbacks.onForkTurn?(turnID)
        }
    }

    @objc private func menuCiteSelection(_ sender: Any?) {
        selectionCoordinator.triggerAsk()
    }

    @objc private func menuSideChatSelection(_ sender: Any?) {
        selectionCoordinator.triggerSideChat()
    }

    // MARK: - Persistent HTML Shell

    private static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return str
    }

    private func loadShellHTML() {
        let initialTheme = AlmaWebThemeCSS.dynamicThemeVariablesCSS(
            isDark: activeColorScheme == .dark,
            typography: activeTypography,
            liquidGlassEnabled: activeLiquidGlass
        )
        activeNavigation = webView.loadHTMLString(Self.shellHTML(initialTheme: initialTheme), baseURL: nil)
    }

    static func shellHTML(initialTheme: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8"/>
        <meta name="viewport" content="width=device-width, initial-scale=1"/>
        <style id="dif-theme-vars">\(initialTheme)</style>
        <style id="dif-sf-symbols">\(AlmaWebAssetSchemeHandler.symbolMaskStylesheetCSS())</style>
        <style>
        \(AlmaWebThemeCSS.sharedMarkdownCSS)
        html, body, #dif-tl-root {
            overflow-anchor: none;
        }
        html {
            scrollbar-width: none;
        }
        html::-webkit-scrollbar, body::-webkit-scrollbar {
            display: none;
            width: 0;
            height: 0;
        }
        #dif-tl-root {
            position: relative;
            width: 100%;
            min-height: 100vh;
        }
        #dif-cite-hl-layer {
            position: absolute;
            inset: 0;
            pointer-events: none;
            z-index: 2;
        }
        .dif-cite-hl-rect {
            position: absolute;
            background: var(--dif-selection);
            border-radius: 2px;
        }
        #dif-jump-cite-hl-layer {
            position: absolute;
            inset: 0;
            pointer-events: none;
            z-index: 3;
            opacity: 1;
            transition: opacity 0.35s ease-out;
        }
        #dif-jump-cite-hl-layer.fading {
            opacity: 0;
        }
        .dif-jump-cite-hl-rect {
            position: absolute;
            background: color-mix(in srgb, var(--dif-accent) 26%, transparent);
            border: 0.75px solid color-mix(in srgb, var(--dif-accent) 55%, transparent);
            border-radius: 4px;
            box-sizing: border-box;
        }
        #dif-tl-column {
            box-sizing: content-box;
        }
        .tl-row {
            contain: layout style;
        }
        .tl-row.tl-row-running-bar {
            contain: style;
        }
        .tl-svg {
            display: inline-block;
            flex: 0 0 auto;
            vertical-align: middle;
            background-color: currentColor;
            -webkit-mask-repeat: no-repeat;
            -webkit-mask-position: center;
            -webkit-mask-size: contain;
            mask-repeat: no-repeat;
            mask-position: center;
            mask-size: contain;
        }
        .tl-chip-icon {
            display: inline-flex;
            align-items: center;
            margin-right: 3px;
            color: var(--dif-accent);
        }
        .tl-orb-canvas {
            display: inline-block;
            flex: 0 0 auto;
            opacity: 0.88;
        }
        .tl-collapse-inner {
            min-height: 0;
            overflow: hidden;
        }
        .tl-arrow {
            transition: transform 0.12s cubic-bezier(0.42, 0.0, 0.18, 1.0);
        }
        .tl-arrow.open { transform: rotate(180deg); }
        .tl-files-pill .tl-arrow.open,
        .tl-assistant-footer.open .tl-files-pill .tl-arrow { transform: rotate(90deg); }
        .tl-prompt-collapse {
            overflow: hidden;
            height: 0;
            opacity: 0;
            transition: height 0.17s cubic-bezier(0.42, 0.0, 0.18, 1.0), opacity 0.125s cubic-bezier(0.42, 0.0, 0.2, 1.0);
        }
        .tl-prompt-collapse:not(.open):not(.animating) {
            display: none;
        }
        .tl-prompt-collapse.open {
            height: auto;
            opacity: 1;
        }
        html.alma-suspended,
        html.alma-suspended *,
        html.alma-suspended *::before,
        html.alma-suspended *::after {
            animation-play-state: paused !important;
        }
        @keyframes tlPulse {
            0%, 100% { transform: scale(0.92); opacity: 0.72; }
            50% { transform: scale(1.1); opacity: 1; }
        }
        @keyframes tlShimmer {
            0% { background-position: 150% 0; }
            100% { background-position: -50% 0; }
        }
        @keyframes tlFlash {
            0% { box-shadow: 0 0 0 2px var(--dif-accent); background: color-mix(in srgb, var(--dif-accent) 14%, transparent); }
            100% { box-shadow: 0 0 0 0 transparent; background: transparent; }
        }
        .tl-highlighted {
            border-radius: 10px;
            box-shadow: 0 0 0 1.5px var(--dif-accent);
            padding: 4px;
            margin: -4px;
        }
        .tl-user-bubble.tl-highlighted {
            margin: 0;
            padding: 10px 15px;
            border-radius: 22px 5px 22px 22px;
            border-color: var(--dif-accent);
            box-shadow: 0 0 0 1.5px var(--dif-accent);
        }
        .tl-flash-hit {
            border-radius: 10px;
            animation: tlFlash 1.4s ease-out;
        }
        .tl-user-bubble.tl-flash-hit {
            border-radius: 22px 5px 22px 22px;
        }

        /* Earlier turns banner */
        .tl-earlier-banner {
            display: flex;
            align-items: center;
            justify-content: center;
            gap: 8px;
            padding-top: 4px;
        }
        .tl-pill-btn {
            appearance: none;
            display: inline-flex;
            align-items: center;
            gap: 5px;
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 11px;
            font-weight: 500;
            color: var(--dif-text2);
            background: var(--dif-panel);
            border: 0.75px solid var(--dif-hairline);
            border-radius: 999px;
            padding: 5px 11px;
            cursor: pointer;
        }
        .tl-pill-btn.secondary { color: var(--dif-text3); }
        .tl-pill-btn:hover:not(:disabled) { background: var(--dif-hover); color: var(--dif-text); }
        .tl-pill-btn:disabled,
        .tl-pill-btn.is-loading {
            opacity: 0.65;
            cursor: default;
            pointer-events: none;
        }
        .tl-pill-btn.is-loading .tl-icon {
            display: inline-flex;
            animation: tl-spin 0.9s linear infinite;
        }
        @keyframes tl-spin {
            from { transform: rotate(0deg); }
            to { transform: rotate(360deg); }
        }

        /* Handover divider */
        .tl-handover {
            display: flex;
            align-items: center;
            gap: 10px;
            margin-bottom: 14px;
        }
        .tl-handover-line {
            flex: 1 1 auto;
            height: 1px;
            background: var(--dif-hairline);
        }
        .tl-handover-badge {
            font-size: 10.5px;
            color: var(--dif-text2);
            background: var(--dif-panel);
            border: 0.75px solid var(--dif-hairline);
            border-radius: 999px;
            padding: 3px 10px;
            white-space: nowrap;
        }
        .tl-handover-detail {
            margin-left: 6px;
            color: var(--dif-text3);
        }

        /* User Bubble */
        .tl-user-wrap {
            display: flex;
            flex-direction: column;
            align-items: flex-end;
            gap: 4px;
        }
        .tl-user-wrap.tl-user-enter-pending,
        .tl-p-running-bar.tl-user-enter-pending {
            opacity: 0 !important;
            visibility: hidden !important;
        }
        @keyframes tlRunningBarRevealFade {
            0% {
                opacity: 0;
            }
            100% {
                opacity: 1;
            }
        }
        .tl-p-running-bar.tl-running-bar-reveal {
            animation: tlRunningBarRevealFade 0.18s ease-out both;
        }
        @keyframes tlUserBubbleFloatIn {
            0% {
                opacity: 0;
                transform: translate3d(0, 14px, 0) scale(0.955);
            }
            62% {
                opacity: 1;
                transform: translate3d(0, -2.5px, 0) scale(1.012);
            }
            100% {
                opacity: 1;
                transform: translate3d(0, 0, 0) scale(1);
            }
        }
        @keyframes tlUserBubbleSheen {
            0% {
                transform: translate3d(-155%, 0, 0) skewX(-16deg);
                opacity: 0;
            }
            16% {
                opacity: 1;
            }
            84% {
                opacity: 1;
            }
            100% {
                transform: translate3d(260%, 0, 0) skewX(-16deg);
                opacity: 0;
            }
        }
        @keyframes tlUserGalleryFloatIn {
            0% {
                opacity: 0;
                transform: translate3d(0, 12px, 0) scale(0.965);
            }
            100% {
                opacity: 1;
                transform: translate3d(0, 0, 0) scale(1);
            }
        }
        @keyframes tlUserFooterFadeIn {
            0% {
                opacity: 0;
                transform: translate3d(0, 4px, 0);
            }
            100% {
                opacity: 1;
                transform: translate3d(0, 0, 0);
            }
        }
        @keyframes tlUserBubbleHandoffRise {
            0% {
                opacity: 0;
                transform: translate3d(0, 26px, 0) scale(0.985, 0.92);
            }
            100% {
                opacity: 1;
                transform: translate3d(0, 0, 0) scale(1, 1);
            }
        }
        @keyframes tlUserBubbleCondense {
            0% {
                opacity: 0;
                transform: translate3d(0, 4px, 0) scale(0.925);
                filter: blur(5.5px);
            }
            65% {
                opacity: 1;
                transform: translate3d(0, 0, 0) scale(1.01);
                filter: blur(0px);
            }
            100% {
                opacity: 1;
                transform: translate3d(0, 0, 0) scale(1);
                filter: blur(0px);
            }
        }
        @keyframes tlUserBubbleCondenseGlow {
            0% {
                opacity: 1;
                box-shadow: 0 0 0 1.5px color-mix(in srgb, var(--dif-accent) 52%, transparent), 0 0 10px 0 color-mix(in srgb, var(--dif-accent) 26%, transparent);
            }
            65% {
                opacity: 0.72;
                box-shadow: 0 0 0 1px color-mix(in srgb, var(--dif-accent) 28%, transparent), 0 0 12px 0 color-mix(in srgb, var(--dif-accent) 16%, transparent);
            }
            100% {
                opacity: 0;
                box-shadow: 0 0 0 0 transparent, 0 0 0 0 transparent;
            }
        }
        @keyframes tlUserGalleryCondense {
            0% {
                opacity: 0;
                transform: translate3d(0, 4px, 0) scale(0.94);
                filter: blur(4.5px);
            }
            100% {
                opacity: 1;
                transform: translate3d(0, 0, 0) scale(1);
                filter: blur(0px);
            }
        }
        @keyframes tlUserBubbleMinimalFade {
            0% {
                opacity: 0;
                transform: translate3d(0, 7px, 0);
            }
            100% {
                opacity: 1;
                transform: translate3d(0, 0, 0);
            }
        }
        /* Style 1: Float & Sheen */
        .tl-user-wrap.tl-user-enter-float .tl-user-bubble {
            position: relative;
            overflow: hidden;
            transform-origin: bottom right;
            animation: tlUserBubbleFloatIn 0.36s cubic-bezier(0.22, 1, 0.36, 1) both;
        }
        .tl-user-wrap.tl-user-enter-float .tl-user-bubble::after {
            content: "";
            position: absolute;
            top: -18%;
            bottom: -18%;
            left: 0;
            width: 44%;
            pointer-events: none;
            background: linear-gradient(
                105deg,
                transparent 0%,
                rgba(255, 255, 255, 0.22) 48%,
                rgba(255, 255, 255, 0.06) 62%,
                transparent 100%
            );
            animation: tlUserBubbleSheen 0.62s cubic-bezier(0.25, 0.8, 0.25, 1) 0.06s both;
        }
        @media (prefers-color-scheme: light) {
            .tl-user-wrap.tl-user-enter-float .tl-user-bubble::after {
                background: linear-gradient(
                    105deg,
                    transparent 0%,
                    rgba(255, 255, 255, 0.52) 48%,
                    rgba(255, 255, 255, 0.14) 62%,
                    transparent 100%
                );
            }
        }
        .tl-user-wrap.tl-user-enter-float .tl-img-gallery {
            transform-origin: bottom right;
            animation: tlUserGalleryFloatIn 0.32s cubic-bezier(0.22, 1, 0.36, 1) both;
        }
        .tl-user-wrap.tl-user-enter-float .tl-user-footer {
            animation: tlUserFooterFadeIn 0.22s ease-out 0.10s both;
        }
        /* Style 2: Handoff Push */
        .tl-user-wrap.tl-user-enter-handoff .tl-user-bubble {
            transform-origin: bottom center;
            animation: tlUserBubbleHandoffRise 0.32s cubic-bezier(0.16, 1, 0.3, 1) 0.05s both;
        }
        .tl-user-wrap.tl-user-enter-handoff .tl-img-gallery {
            transform-origin: bottom center;
            animation: tlUserBubbleHandoffRise 0.30s cubic-bezier(0.16, 1, 0.3, 1) 0.05s both;
        }
        .tl-user-wrap.tl-user-enter-handoff .tl-user-footer {
            animation: tlUserFooterFadeIn 0.20s ease-out 0.14s both;
        }
        /* Style 3: Pulse & Condense */
        .tl-user-wrap.tl-user-enter-condense .tl-user-bubble {
            position: relative;
            transform-origin: bottom right;
            animation: tlUserBubbleCondense 0.36s cubic-bezier(0.22, 1, 0.36, 1) both;
        }
        .tl-user-wrap.tl-user-enter-condense .tl-user-bubble::after {
            content: "";
            position: absolute;
            inset: 0;
            border-radius: inherit;
            pointer-events: none;
            animation: tlUserBubbleCondenseGlow 0.44s ease-out both;
        }
        .tl-user-wrap.tl-user-enter-condense .tl-img-gallery {
            transform-origin: bottom right;
            animation: tlUserGalleryCondense 0.32s cubic-bezier(0.22, 1, 0.36, 1) both;
        }
        .tl-user-wrap.tl-user-enter-condense .tl-user-footer {
            animation: tlUserFooterFadeIn 0.20s ease-out 0.12s both;
        }
        /* Style 4: Minimal Fade */
        .tl-user-wrap.tl-user-enter-minimal .tl-user-bubble,
        .tl-user-wrap.tl-user-enter-minimal .tl-img-gallery {
            animation: tlUserBubbleMinimalFade 0.17s cubic-bezier(0.2, 0.8, 0.2, 1) both;
        }
        .tl-user-wrap.tl-user-enter-minimal .tl-user-footer {
            animation: tlUserFooterFadeIn 0.14s ease-out 0.04s both;
        }
        @media (prefers-reduced-motion: reduce) {
            .tl-user-wrap.tl-user-enter-pending,
            .tl-p-running-bar.tl-user-enter-pending {
                opacity: 1 !important;
                visibility: visible !important;
            }
            .tl-p-running-bar.tl-running-bar-reveal,
            .tl-user-wrap.tl-user-enter-float .tl-user-bubble,
            .tl-user-wrap.tl-user-enter-float .tl-user-bubble::after,
            .tl-user-wrap.tl-user-enter-float .tl-img-gallery,
            .tl-user-wrap.tl-user-enter-float .tl-user-footer,
            .tl-user-wrap.tl-user-enter-handoff .tl-user-bubble,
            .tl-user-wrap.tl-user-enter-handoff .tl-img-gallery,
            .tl-user-wrap.tl-user-enter-handoff .tl-user-footer,
            .tl-user-wrap.tl-user-enter-condense .tl-user-bubble,
            .tl-user-wrap.tl-user-enter-condense .tl-user-bubble::after,
            .tl-user-wrap.tl-user-enter-condense .tl-img-gallery,
            .tl-user-wrap.tl-user-enter-condense .tl-user-footer,
            .tl-user-wrap.tl-user-enter-minimal .tl-user-bubble,
            .tl-user-wrap.tl-user-enter-minimal .tl-img-gallery,
            .tl-user-wrap.tl-user-enter-minimal .tl-user-footer {
                animation: none !important;
            }
        }
        #dif-tl-collapse-floor {
            width: 100%;
            height: 0px;
            pointer-events: none;
        }
        .tl-img-gallery {
            display: flex;
            flex-wrap: wrap;
            justify-content: flex-end;
            gap: 6px;
        }
        .tl-img-thumb-btn {
            appearance: none;
            padding: 0;
            border: 1px solid var(--dif-glass-border);
            border-radius: 12px;
            overflow: hidden;
            background: var(--dif-glass-bg);
            box-shadow: var(--dif-glass-shadow-sm);
            cursor: pointer;
            max-width: 180px;
            max-height: 140px;
        }
        .tl-img-thumb-btn img {
            display: block;
            max-width: 180px;
            max-height: 140px;
            object-fit: cover;
        }
        .tl-user-bubble {
            background: var(--dif-glass-bg-elevated);
            backdrop-filter: var(--dif-glass-blur);
            -webkit-backdrop-filter: var(--dif-glass-blur);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow);
            border-radius: 22px 5px 22px 22px;
            padding: 10px 15px;
            color: var(--md-color-body);
            font-family: var(--md-user-font);
            font-size: var(--md-user-size);
            font-weight: var(--md-user-weight);
            font-style: var(--md-user-style);
            text-shadow: var(--md-user-shadow);
            line-height: var(--md-line-height);
            word-wrap: break-word;
            overflow-wrap: break-word;
        }
        @media (prefers-color-scheme: light) {
            .tl-user-bubble { background: var(--dif-glass-bg-light); }
        }
        .tl-user-bubble.tl-guest-bubble {
            border-color: rgba(167, 139, 250, 0.42);
            background: linear-gradient(135deg, rgba(139, 92, 246, 0.12), rgba(139, 92, 246, 0.05)), var(--dif-glass-bg-elevated);
        }
        @media (prefers-color-scheme: light) {
            .tl-user-bubble.tl-guest-bubble {
                border-color: rgba(124, 58, 237, 0.30);
                background: linear-gradient(135deg, rgba(124, 58, 237, 0.08), rgba(124, 58, 237, 0.03)), var(--dif-glass-bg-light);
            }
        }
        .tl-guest-sender-badge {
            display: inline-flex;
            align-items: center;
            gap: 4px;
            font-size: 11px;
            font-weight: 600;
            line-height: 1.25;
            color: #a78bfa;
            background: rgba(139, 92, 246, 0.14);
            border: 0.7px solid rgba(167, 139, 250, 0.30);
            border-radius: 999px;
            padding: 2px 8px;
            margin-bottom: 6px;
            width: fit-content;
        }
        @media (prefers-color-scheme: light) {
            .tl-guest-sender-badge {
                color: #6d28d9;
                background: rgba(124, 58, 237, 0.10);
                border-color: rgba(124, 58, 237, 0.24);
            }
        }
        .tl-user-text.collapsed {
            position: relative;
            max-height: calc(var(--md-line-height) * 5.2);
            overflow: hidden;
            -webkit-mask-image: linear-gradient(to bottom, black calc(100% - 28px), transparent);
            mask-image: linear-gradient(to bottom, black calc(100% - 28px), transparent);
        }
        .dif-md.tl-user-md {
            color: inherit;
            font-family: var(--md-user-font);
            font-size: var(--md-user-size);
            font-weight: var(--md-user-weight);
            font-style: var(--md-user-style);
            text-shadow: var(--md-user-shadow);
            line-height: var(--md-line-height);
        }
        .dif-md.tl-user-md p {
            margin: 0 0 calc(var(--md-block-spacing) * 0.72) 0;
        }
        .dif-md.tl-user-md h1,
        .dif-md.tl-user-md h2,
        .dif-md.tl-user-md h3,
        .dif-md.tl-user-md h4,
        .dif-md.tl-user-md h5,
        .dif-md.tl-user-md h6 {
            margin: calc(var(--md-block-spacing) * 0.9) 0 calc(var(--md-block-spacing) * 0.45) 0;
            line-height: 1.3;
        }
        .dif-md.tl-user-md h1 {
            font-size: 1.24em;
            padding-bottom: 3px;
        }
        .dif-md.tl-user-md h2 {
            font-size: 1.15em;
            padding-bottom: 2px;
        }
        .dif-md.tl-user-md h3 { font-size: 1.07em; }
        .dif-md.tl-user-md h4,
        .dif-md.tl-user-md h5,
        .dif-md.tl-user-md h6 { font-size: 1em; }
        .dif-md.tl-user-md ol {
            list-style-type: decimal;
        }
        .dif-md.tl-user-md ul,
        .dif-md.tl-user-md ol {
            margin: 0 0 calc(var(--md-block-spacing) * 0.72) 0;
            padding-left: 18px;
        }
        .dif-md.tl-user-md blockquote {
            margin: 0 0 calc(var(--md-block-spacing) * 0.72) 0;
            padding: 5px 10px;
        }
        .dif-md.tl-user-md hr {
            margin: calc(var(--md-block-spacing) * 0.85) 0;
        }
        .dif-md.tl-user-md .md-code-card,
        .dif-md.tl-user-md .md-table-card {
            margin: 6px 0;
            max-width: 100%;
        }
        .dif-md.tl-user-md .tl-leading-ws {
            white-space: pre-wrap;
            user-select: none;
            -webkit-user-select: none;
        }
        .tl-chip-strip {
            display: flex;
            flex-wrap: wrap;
            gap: 5px;
            margin-bottom: 7px;
        }
        .tl-file-chip, .tl-ref-pill, .tl-session-pill {
            display: inline-flex;
            align-items: center;
            gap: 4px;
            font-size: 11px;
            font-weight: 500;
            color: var(--dif-text2);
            background: var(--dif-glass-pill-bg);
            border: 0.7px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            border-radius: 999px;
            padding: 2px 8px;
        }
        .tl-ref-pill, .tl-session-pill {
            appearance: none;
            cursor: pointer;
            color: var(--dif-accent);
        }
        .tl-ref-pill.has-comment {
            flex-direction: column;
            align-items: flex-start;
            gap: 3px;
            max-width: 100%;
            border-radius: 10px;
            padding: 5px 9px;
            text-align: left;
        }
        .tl-ref-quote-row {
            display: inline-flex;
            align-items: center;
            gap: 4px;
            max-width: 100%;
        }
        .tl-ref-quote {
            min-width: 0;
            white-space: normal;
            word-break: break-word;
        }
        .tl-ref-comment-row {
            display: inline-flex;
            align-items: flex-start;
            gap: 4px;
            max-width: 100%;
            color: var(--dif-text);
            font-weight: 500;
            line-height: 1.38;
        }
        .tl-ref-comment-icon {
            display: inline-flex;
            align-items: center;
            flex: 0 0 auto;
            color: var(--dif-orange);
            margin-top: 2px;
        }
        .tl-ref-comment {
            min-width: 0;
            white-space: normal;
            word-break: break-word;
        }
        .tl-ref-pill:hover, .tl-session-pill:hover { background: var(--dif-hover); }
        .tl-img-ref-pill {
            appearance: none;
            display: inline-flex;
            align-items: center;
            vertical-align: -1.5px;
            gap: 3.5px;
            padding: 1px 5.5px;
            margin: 0 2px;
            border-radius: 5.5px;
            background: rgba(59, 130, 246, 0.24);
            border: 0.85px solid rgba(59, 130, 246, 0.56);
            color: #93C5FD;
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 11px;
            font-weight: 600;
            line-height: 1.35;
            cursor: pointer;
        }
        .tl-img-ref-pill:hover { background: rgba(59, 130, 246, 0.34); }
        @media (prefers-color-scheme: light) {
            .tl-img-ref-pill {
                background: rgba(59, 130, 246, 0.13);
                border-color: rgba(59, 130, 246, 0.38);
                color: #1D4ED8;
            }
            .tl-img-ref-pill:hover { background: rgba(59, 130, 246, 0.20); }
        }
        .tl-quoted-card {
            margin-bottom: 7px;
            border: 0.75px solid var(--dif-glass-border);
            border-radius: 8px;
            background: var(--dif-glass-well-bg);
            box-shadow: var(--dif-glass-shadow-sm);
            overflow: hidden;
        }
        .tl-quoted-hdr {
            appearance: none;
            width: 100%;
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: 8px;
            border: none;
            border-bottom: 0.75px solid var(--dif-glass-border);
            background: var(--dif-glass-hdr-bg);
            padding: 4px 8px;
            font-family: var(--md-code-font);
            font-size: 10.5px;
            color: var(--dif-accent);
            cursor: pointer;
        }
        .tl-quoted-hdr:hover { background: var(--dif-hover); }
        .tl-quote-lines { color: var(--dif-text3); }
        .tl-quoted-pre {
            margin: 0;
            padding: 6px 8px;
            max-height: 140px;
            overflow: auto;
            font-family: var(--md-code-font);
            font-size: 10.5px;
            color: var(--dif-text2);
        }
        .tl-show-more-btn {
            appearance: none;
            border: none;
            background: transparent;
            color: var(--dif-accent);
            font-family: -apple-system, sans-serif;
            font-size: 11px;
            font-weight: 500;
            padding: 5px 0 0 0;
            display: inline-flex;
            align-items: center;
            gap: 4px;
            cursor: pointer;
        }
        .tl-full-prompt {
            margin: 8px 0 0 0;
            padding: 8px;
            max-height: 180px;
            overflow: auto;
            border-radius: 8px;
            background: var(--dif-glass-well-bg);
            border: 0.7px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            font-family: var(--md-code-font);
            font-size: 10.5px;
            color: var(--dif-text2);
            white-space: pre-wrap;
        }
        .tl-user-footer {
            display: flex;
            align-items: center;
            justify-content: flex-end;
            gap: 5px;
            height: 20px;
            padding-right: 4px;
        }
        .tl-hover-tools {
            display: flex;
            align-items: center;
            gap: 4px;
            opacity: 0;
            transition: opacity 0.14s ease-out;
        }
        .tl-user-wrap:hover .tl-hover-tools { opacity: 1; }
        .tl-icon-btn {
            appearance: none;
            border: none;
            width: 22px;
            height: 20px;
            border-radius: 5px;
            background: color-mix(in srgb, var(--dif-hover) 65%, transparent);
            color: var(--dif-text2);
            font-size: 11px;
            cursor: pointer;
            display: inline-flex;
            align-items: center;
            justify-content: center;
        }
        .tl-icon-btn:hover { background: var(--dif-hover); color: var(--dif-text); }
        .tl-time-label {
            font-family: var(--md-code-font);
            font-size: 10px;
            color: var(--dif-text3);
        }

        /* Activity Cluster */
        .tl-activity-hdr {
            --tl-cutout: var(--dif-glass-cutout);
            display: flex;
            align-items: center;
            gap: 10px;
            min-height: 32px;
            padding: 2px 8px;
            margin: 0 -8px;
            border-radius: 8px;
            transition: background 0.14s ease-out, box-shadow 0.14s ease-out;
        }
        .tl-activity-hdr:hover {
            background: var(--dif-glass-activity-hover);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            box-shadow: var(--dif-glass-activity-ring);
            --tl-cutout: var(--dif-glass-cutout-hover);
        }
        .tl-phase-stack {
            display: inline-flex;
            align-items: center;
            padding: 2px 2px;
        }
        .tl-phase-badge {
            appearance: none;
            width: 24px;
            height: 24px;
            padding: 0;
            line-height: 0;
            border-radius: 999px;
            background: var(--dif-glass-badge-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 1px solid var(--dif-glass-badge-border);
            color: var(--dif-text2);
            display: inline-flex;
            align-items: center;
            justify-content: center;
            cursor: pointer;
            margin-left: -8px;
            position: relative;
            transition: transform 0.15s ease, border-color 0.15s ease, box-shadow 0.14s ease-out, color 0.14s ease;
        }
        .tl-phase-badge:first-child { margin-left: 0; }
        .tl-phase-badge:not(:first-child) {
            box-shadow: 0 0 0 1.5px var(--tl-cutout);
        }
        .tl-phase-badge:hover {
            border-color: color-mix(in srgb, var(--dif-text) 28%, transparent);
            color: var(--dif-text);
            transform: scale(1.06);
            z-index: 8;
        }
        .tl-phase-badge.selected {
            background: var(--dif-glass-badge-selected-bg);
            border-color: color-mix(in srgb, var(--dif-text) 36%, transparent);
            color: var(--dif-text);
            z-index: 5;
        }
        .tl-phase-badge.alive {
            border-color: var(--dif-accent);
            animation: tlPulse 1.6s ease-in-out infinite;
        }
        .tl-phase-overflow {
            appearance: none;
            height: 24px;
            padding: 0 7px;
            border-radius: 999px;
            background: var(--dif-glass-badge-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 1px solid var(--dif-glass-badge-border);
            box-shadow: 0 0 0 1.5px var(--tl-cutout);
            color: var(--dif-text2);
            font-family: var(--md-code-font);
            font-size: 10px;
            font-weight: 600;
            cursor: pointer;
            margin-right: -4px;
            position: relative;
        }
        .tl-activity-summary-btn {
            appearance: none;
            flex: 1 1 auto;
            border: none;
            background: transparent;
            text-align: left;
            display: flex;
            align-items: center;
            gap: 6px;
            font-family: -apple-system, sans-serif;
            font-size: 12.5px;
            color: var(--dif-text);
            cursor: pointer;
            padding: 0;
        }
        .tl-activity-summary-btn .muted { color: var(--dif-text2); font-weight: 400; }
        .tl-chevron {
            color: var(--dif-text3);
            opacity: 0;
            transition: transform 0.1s cubic-bezier(0.22, 1, 0.36, 1), opacity 0.075s ease;
        }
        .tl-activity-hdr:hover .tl-chevron,
        .tl-activity-cluster.open .tl-chevron {
            opacity: 0.9;
        }
        .tl-activity-cluster.open .tl-chevron { transform: rotate(180deg); }
        .tl-activity-body {
            overflow: hidden;
            height: 0;
            opacity: 0;
            transition: height 0.17s cubic-bezier(0.42, 0.0, 0.18, 1.0), opacity 0.125s cubic-bezier(0.42, 0.0, 0.2, 1.0);
        }
        .tl-activity-cluster:not(.open) > .tl-activity-body:not(.animating) {
            display: none;
        }
        .tl-activity-cluster.open > .tl-activity-body {
            height: auto;
            opacity: 1;
        }
        .tl-think-block {
            display: flex;
            align-items: flex-start;
            gap: 7px;
            padding-left: 10px;
            margin: 3px 0;
            max-height: 220px;
            overflow: auto;
            border-left: 1.5px solid color-mix(in srgb, var(--dif-text3) 45%, transparent);
            font-family: var(--md-thinking-font);
            font-size: var(--md-thinking-size);
            font-weight: var(--md-thinking-weight);
            font-style: var(--md-thinking-style);
            text-shadow: var(--md-thinking-shadow);
            line-height: 1.5;
            color: var(--dif-text2);
            word-wrap: break-word;
            overflow-wrap: break-word;
        }
        .tl-think-block.live {
            border-left-color: color-mix(in srgb, var(--dif-accent) 65%, transparent);
        }
        .tl-think-live-badge {
            flex: 0 0 auto;
            margin-top: 2px;
        }
        .tl-think-body {
            flex: 1 1 auto;
            min-width: 0;
        }
        .tl-think-visible {
            display: block;
            white-space: pre-wrap;
        }
        .tl-activity-rail {
            margin-left: 11px;
            padding-left: 13px;
            padding-top: 4px;
            padding-bottom: 2px;
            border-left: 1px solid color-mix(in srgb, var(--dif-text3) 18%, transparent);
            display: flex;
            flex-direction: column;
            gap: 6px;
        }
        .tl-phase-subhdr {
            font-size: 12px;
            color: var(--dif-text2);
            margin-bottom: 3px;
        }
        .tl-phase-subhdr strong { color: var(--dif-text); font-weight: 500; }

        /* Tool rows */
        .tl-tool-hdr {
            appearance: none;
            width: 100%;
            border: none;
            background: transparent;
            text-align: left;
            display: flex;
            align-items: center;
            gap: 6px;
            padding: 3.5px 6px;
            margin: 0 -6px;
            border-radius: 5px;
            font-family: -apple-system, sans-serif;
            font-size: 12px;
            color: var(--dif-text);
            cursor: default;
        }
        .tl-tool-hdr.clickable { cursor: pointer; }
        .tl-tool-hdr.clickable:hover { background: var(--dif-hover); }
        .tl-tool-dot {
            flex: 0 0 auto;
            display: inline-flex;
            align-items: center;
            justify-content: center;
        }
        .tl-tool-dot.error { color: var(--dif-removed); }
        .tl-tool-dot.running {
            width: 6px;
            height: 6px;
            border-radius: 999px;
            background: var(--dif-orange);
            animation: tlPulse 1.5s ease-in-out infinite;
        }
        .tl-tool-chevron {
            margin-left: 2px;
            color: var(--dif-text3);
            opacity: 0;
            transition: transform 0.1s cubic-bezier(0.22, 1, 0.36, 1), opacity 0.07s ease;
        }
        .tl-tool-hdr.clickable:hover .tl-tool-chevron,
        .tl-tool-row.open .tl-tool-chevron {
            opacity: 0.85;
        }
        .tl-tool-row.open .tl-tool-chevron {
            transform: rotate(180deg);
        }
        .tl-tool-collapse {
            overflow: hidden;
            height: 0;
            opacity: 0;
            transition: height 0.17s cubic-bezier(0.42, 0.0, 0.18, 1.0), opacity 0.125s cubic-bezier(0.42, 0.0, 0.2, 1.0);
        }
        .tl-tool-row:not(.open) > .tl-tool-collapse:not(.animating) {
            display: none;
        }
        .tl-tool-row.open > .tl-tool-collapse {
            height: auto;
            opacity: 1;
        }
        .tl-tool-verb { font-weight: 500; color: var(--dif-text); white-space: nowrap; }
        .tl-tool-obj {
            color: var(--dif-text2);
            font-family: var(--md-tool-font);
            font-size: var(--md-tool-size);
            overflow: hidden;
            text-overflow: ellipsis;
            white-space: nowrap;
        }
        .tl-tool-row.running .tl-tool-verb {
            background: linear-gradient(90deg, color-mix(in srgb, var(--dif-text) 62%, transparent) 0%, color-mix(in srgb, var(--dif-text) 62%, transparent) 34%, var(--dif-text) 50%, color-mix(in srgb, var(--dif-text) 62%, transparent) 66%, color-mix(in srgb, var(--dif-text) 62%, transparent) 100%);
            background-size: 200% 100%;
            -webkit-background-clip: text;
            color: transparent;
            animation: tlShimmer 1.65s linear infinite;
        }
        .tl-tool-row.running .tl-tool-obj {
            background: linear-gradient(90deg, var(--dif-text2) 0%, var(--dif-text2) 34%, var(--dif-text) 50%, var(--dif-text2) 66%, var(--dif-text2) 100%);
            background-size: 200% 100%;
            -webkit-background-clip: text;
            color: transparent;
            animation: tlShimmer 1.65s linear infinite;
        }
        .tl-diff-plus {
            font-family: var(--md-code-font);
            font-size: 10px;
            font-weight: 600;
            color: var(--dif-added);
            margin-left: 4px;
        }
        .tl-diff-minus {
            font-family: var(--md-code-font);
            font-size: 10px;
            font-weight: 600;
            color: var(--dif-removed);
            margin-left: 3px;
        }
        .tl-tool-well {
            margin: 4px 0 4px 12px;
            padding: 8px;
            max-height: 240px;
            overflow: auto;
            border-radius: 7px;
            background: var(--dif-glass-well-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
        }
        .tl-tool-sec-lbl {
            font-size: 10px;
            font-weight: 600;
            color: var(--dif-text3);
            text-transform: uppercase;
            margin-bottom: 3px;
        }
        .tl-tool-pre {
            margin: 0 0 6px 0;
            font-family: var(--md-tool-font);
            font-size: var(--md-tool-size);
            font-weight: var(--md-tool-weight);
            color: var(--dif-text2);
            white-space: pre-wrap;
            word-break: break-word;
        }
        .tl-tool-pre:last-child { margin-bottom: 0; }
        .tl-tool-pre.error { color: var(--dif-removed); }
        .tl-perm-chip {
            display: inline-flex;
            align-items: center;
            gap: 6px;
            padding: 4px 8px;
            border-radius: 6px;
            background: var(--dif-glass-chip-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.7px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            font-size: 11px;
            color: var(--dif-text2);
        }
        .tl-perm-badge {
            font-size: 10px;
            font-weight: 600;
            color: var(--dif-added);
        }

        /* Live Orb & Waiting */
        .tl-activity-live-hdr, .tl-waiting-row {
            display: flex;
            align-items: center;
            gap: 7px;
        }
        .tl-waiting-row.compact { padding-top: 2px; }
        .tl-orb {
            display: inline-block;
            width: 15px;
            height: 15px;
            border-radius: 999px;
            background: radial-gradient(circle at 35% 35%, #93C5FD, var(--dif-accent) 65%, var(--dif-indigo));
            animation: tlPulse 1.5s ease-in-out infinite;
        }
        .tl-orb.small { width: 12px; height: 12px; }
        .tl-shimmer-text {
            font-size: 12.5px;
            font-weight: 500;
            background: linear-gradient(90deg, var(--dif-text2) 0%, var(--dif-text2) 34%, var(--dif-text) 50%, var(--dif-text2) 66%, var(--dif-text2) 100%);
            background-size: 200% 100%;
            -webkit-background-clip: text;
            color: transparent;
            animation: tlShimmer 1.8s linear infinite;
        }

        /* Subagents */
        .tl-subagent-group {
            padding: 10px;
            border-radius: 12px;
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            background: var(--dif-glass-bg);
            backdrop-filter: var(--dif-glass-blur);
            -webkit-backdrop-filter: var(--dif-glass-blur);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow);
            display: flex;
            flex-direction: column;
            gap: 8px;
        }
        .tl-subagent-group.running {
            border-color: color-mix(in srgb, var(--dif-indigo) 45%, var(--dif-glass-border));
        }
        .tl-subagent-group-hdr {
            display: flex;
            align-items: center;
            justify-content: space-between;
            font-size: 11.5px;
            font-weight: 600;
            color: var(--dif-text);
        }
        .tl-subagent-group-hint {
            font-size: 10.5px;
            font-weight: 500;
            color: var(--dif-text3);
        }
        .tl-subagent-group-list { display: flex; flex-direction: column; gap: 6px; }
        .tl-subagent-card {
            border-radius: 9px;
            background: var(--dif-glass-well-bg);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            overflow: hidden;
        }
        .tl-sub-hdr {
            appearance: none;
            width: 100%;
            border: none;
            background: transparent;
            padding: 8px 10px;
            display: flex;
            align-items: center;
            gap: 7px;
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            cursor: pointer;
            text-align: left;
        }
        .tl-sub-hdr:hover { background: var(--dif-hover); }
        .tl-sub-dot {
            width: 8px;
            height: 8px;
            border-radius: 999px;
            flex: 0 0 auto;
        }
        .tl-sub-dot.live { animation: tlPulse 1.3s ease-in-out infinite; }
        .tl-sub-title {
            font-size: 12px;
            font-weight: 600;
            color: var(--dif-text);
            white-space: nowrap;
            overflow: hidden;
            text-overflow: ellipsis;
        }
        .tl-sub-badge {
            font-size: 10px;
            font-weight: 500;
            padding: 1.5px 6px;
            border-radius: 999px;
            white-space: nowrap;
        }
        .tl-sub-badge.indigo {
            color: var(--dif-indigo);
            background: color-mix(in srgb, var(--dif-indigo) 14%, transparent);
        }
        .tl-sub-badge.accent {
            color: var(--dif-accent);
            background: color-mix(in srgb, var(--dif-accent) 14%, transparent);
        }
        .tl-spacer { flex: 1 1 auto; }
        .tl-sub-stat {
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-variant-numeric: tabular-nums;
            font-size: 9.5px;
            color: var(--dif-text3);
        }
        .tl-sub-status {
            font-size: 10px;
            font-weight: 600;
            white-space: nowrap;
        }
        .tl-sub-snippet {
            appearance: none;
            width: 100%;
            border: none;
            border-top: 0.7px solid var(--dif-hairline);
            background: transparent;
            padding: 6px 10px;
            text-align: left;
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 11px;
            color: var(--dif-text2);
            line-height: 1.4;
            cursor: pointer;
            display: -webkit-box;
            -webkit-line-clamp: 2;
            -webkit-box-orient: vertical;
            overflow: hidden;
        }
        .tl-sub-snippet:hover { background: var(--dif-hover); }

        /* Status, Requests & Errors */
        .tl-status-note {
            display: inline-flex;
            align-items: center;
            gap: 6px;
            padding: 5px 9px;
            border-radius: 7px;
            background: var(--dif-glass-chip-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            font-family: var(--md-code-font);
            font-size: 11px;
            color: var(--dif-text2);
        }
        .tl-status-note.error {
            background: color-mix(in srgb, var(--dif-removed) 8%, transparent);
            border-color: color-mix(in srgb, var(--dif-removed) 28%, transparent);
            color: var(--dif-removed);
        }
        .tl-error-banner {
            display: flex;
            align-items: flex-start;
            gap: 7px;
            padding: 10px;
            border-radius: 8px;
            background: color-mix(in srgb, var(--dif-removed) 8%, transparent);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.75px solid color-mix(in srgb, var(--dif-removed) 32%, transparent);
            box-shadow: var(--dif-glass-shadow-sm);
            font-size: 12px;
            color: var(--dif-text);
        }
        .tl-error-icon { color: var(--dif-removed); }
        .tl-req-card {
            padding: 10px 12px;
            border-radius: 10px;
            background: var(--dif-glass-bg-elevated);
            backdrop-filter: var(--dif-glass-blur);
            -webkit-backdrop-filter: var(--dif-glass-blur);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow);
            display: flex;
            flex-direction: column;
            gap: 8px;
        }
        .tl-req-card.pending {
            border-color: color-mix(in srgb, var(--dif-orange) 45%, var(--dif-glass-border));
        }
        .tl-skill-card {
            padding: 10px 12px;
            border-radius: 10px;
            background: var(--dif-glass-bg-elevated);
            backdrop-filter: var(--dif-glass-blur);
            -webkit-backdrop-filter: var(--dif-glass-blur);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow);
            display: flex;
            flex-direction: column;
            gap: 6px;
        }
        .tl-skill-card.suggested {
            border-color: color-mix(in srgb, var(--dif-accent) 42%, var(--dif-glass-border));
        }
        .tl-skill-card.saved {
            border-color: color-mix(in srgb, var(--dif-added) 38%, var(--dif-glass-border));
        }
        .tl-skill-card.progress {
            padding: 8px 12px;
            border-style: dashed;
        }
        .tl-skill-progress-row {
            display: flex;
            align-items: center;
            gap: 7px;
            font-size: 11.5px;
            color: var(--dif-text-2);
        }
        .tl-skill-hdr {
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: 8px;
        }
        .tl-skill-hdr-left {
            display: flex;
            align-items: center;
            flex-wrap: wrap;
            gap: 6px;
            font-size: 12px;
            font-weight: 600;
            color: var(--dif-text);
        }
        .tl-skill-icon {
            display: inline-flex;
            align-items: center;
            justify-content: center;
        }
        .tl-skill-icon.suggested,
        .tl-skill-icon.accent {
            color: var(--dif-accent);
        }
        .tl-skill-icon.saved {
            color: var(--dif-added);
        }
        .tl-skill-name {
            font-family: var(--dif-font-mono);
            font-size: 11px;
            font-weight: 600;
            padding: 1px 6px;
            border-radius: 5px;
            background: var(--dif-chip);
            color: var(--dif-text);
        }
        .tl-skill-badge {
            font-size: 10px;
            font-weight: 600;
            padding: 1px 6px;
            border-radius: 999px;
            background: var(--dif-chip);
            color: var(--dif-text-2);
        }
        .tl-skill-badge.decide {
            color: var(--dif-accent);
            background: color-mix(in srgb, var(--dif-accent) 14%, transparent);
        }
        .tl-skill-desc {
            font-size: 12px;
            line-height: 1.45;
            color: var(--dif-text-2);
        }
        .tl-skill-path {
            font-family: var(--dif-font-mono);
            font-size: 10.5px;
            color: var(--dif-text-3);
            word-break: break-all;
        }
        .tl-skill-preview {
            margin-top: 2px;
            border-radius: 7px;
            border: 0.75px solid var(--dif-hairline);
            background: color-mix(in srgb, var(--dif-window) 78%, transparent);
            max-height: 420px;
            overflow: auto;
        }
        .tl-skill-fm {
            border-bottom: 0.75px solid var(--dif-hairline);
            background: color-mix(in srgb, var(--dif-chip) 38%, transparent);
        }
        .tl-skill-fm-summary {
            cursor: pointer;
            padding: 6px 10px;
            font-size: 11px;
            font-weight: 500;
            color: var(--dif-text-2);
            user-select: none;
        }
        .tl-skill-fm .tl-skill-pre {
            padding-top: 0;
        }
        .tl-skill-md {
            padding: 10px 12px;
            --md-body-size: 12.5px;
            --md-line-height: 19.5px;
        }
        .tl-skill-pre {
            margin: 0;
            padding: 9px 10px;
            font-family: var(--dif-font-mono);
            font-size: 11px;
            line-height: 1.48;
            white-space: pre-wrap;
            word-break: break-word;
            color: var(--dif-text);
        }
        .tl-skill-actions {
            display: flex;
            align-items: center;
            flex-wrap: wrap;
            gap: 6px;
            margin-top: 2px;
        }
        .tl-skill-btn {
            appearance: none;
            -webkit-appearance: none;
            border: 0.75px solid var(--dif-glass-border);
            border-radius: 7px;
            padding: 4px 10px;
            font-size: 11.5px;
            font-weight: 600;
            cursor: pointer;
            background: var(--dif-chip);
            color: var(--dif-text);
            transition: opacity 0.12s ease, background-color 0.12s ease;
        }
        .tl-skill-btn:hover {
            opacity: 0.9;
        }
        .tl-skill-btn.primary {
            background: var(--dif-accent);
            border-color: var(--dif-accent);
            color: #ffffff;
        }
        .tl-skill-btn.ghost {
            background: transparent;
            color: var(--dif-text-2);
        }
        .tl-phase-group .tl-req-card {
            margin: 4px 0;
        }
        .tl-phase-group .tl-req-card + .tl-req-card {
            margin-top: 6px;
        }
        .tl-req-hdr {
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: 8px;
            font-size: 12px;
            font-weight: 600;
        }
        .tl-req-card.expandable {
            gap: 0;
        }
        .tl-req-toggle {
            appearance: none;
            -webkit-appearance: none;
            background: transparent;
            border: none;
            padding: 0;
            margin: 0;
            width: 100%;
            text-align: left;
            color: inherit;
            font: inherit;
            cursor: pointer;
            border-radius: 6px;
        }
        .tl-req-toggle:hover {
            opacity: 0.9;
        }
        .tl-req-hdr-right {
            display: inline-flex;
            align-items: center;
            gap: 6px;
            flex-shrink: 0;
        }
        .tl-req-chevron {
            color: var(--dif-text3);
            transition: transform 0.2s cubic-bezier(0.22, 1, 0.36, 1), color 0.15s ease;
        }
        .tl-req-card.open .tl-req-chevron {
            transform: rotate(90deg);
            color: var(--dif-text2);
        }
        .tl-req-collapse {
            overflow: hidden;
            will-change: height, opacity;
        }
        .tl-req-card:not(.open) > .tl-req-collapse:not(.animating) {
            display: none;
            height: 0;
            opacity: 0;
        }
        .tl-req-body {
            padding-top: 8px;
            margin-top: 8px;
            border-top: 0.5px solid var(--dif-hairline);
            display: flex;
            flex-direction: column;
            gap: 8px;
        }
        .tl-req-answers {
            display: flex;
            flex-direction: column;
            gap: 7px;
        }
        .tl-req-qa {
            display: flex;
            flex-direction: column;
            gap: 2px;
            padding: 6px 8px;
            border-radius: 7px;
            background: color-mix(in srgb, var(--dif-glass-chip-bg) 72%, transparent);
            border: 0.5px solid color-mix(in srgb, var(--dif-hairline) 75%, transparent);
        }
        .tl-req-q {
            font-size: 11px;
            font-weight: 600;
            color: var(--dif-text2);
            line-height: 1.4;
            white-space: pre-wrap;
            word-break: break-word;
        }
        .tl-req-q-sub {
            font-size: 10.5px;
            color: var(--dif-text3);
            line-height: 1.4;
            white-space: pre-wrap;
            word-break: break-word;
        }
        .tl-req-a {
            font-size: 11.5px;
            color: var(--dif-text);
            line-height: 1.45;
            white-space: pre-wrap;
            word-break: break-word;
        }
        .tl-req-badge {
            font-size: 10px;
            font-weight: 600;
            padding: 2px 7px;
            border-radius: 999px;
        }
        .tl-req-badge.warn {
            color: var(--dif-orange);
            background: color-mix(in srgb, var(--dif-orange) 15%, transparent);
        }
        .tl-req-badge.ok {
            color: var(--dif-added);
            background: color-mix(in srgb, var(--dif-added) 15%, transparent);
        }
        .tl-req-badge.danger {
            color: var(--dif-removed);
            background: color-mix(in srgb, var(--dif-removed) 15%, transparent);
        }
        .tl-req-badge.muted {
            color: var(--dif-text3);
            background: color-mix(in srgb, var(--dif-text3) 14%, transparent);
        }
        .tl-req-detail {
            font-family: var(--md-code-font);
            font-size: 11px;
            color: var(--dif-text2);
            white-space: pre-wrap;
        }
        .tl-req-actions { display: flex; gap: 6px; }
        .tl-req-btn {
            appearance: none;
            border: 0.75px solid var(--dif-hairline);
            background: var(--dif-elevated);
            color: var(--dif-text);
            font-size: 11px;
            font-weight: 500;
            padding: 4px 10px;
            border-radius: 6px;
            cursor: pointer;
        }
        .tl-req-btn.primary {
            background: var(--dif-accent);
            border-color: var(--dif-accent);
            color: #fff;
        }
        .tl-req-btn.danger { color: var(--dif-removed); }

        /* Assistant Footer */
        .tl-assistant-footer {
            display: flex;
            flex-direction: column;
            padding-top: 0;
        }
        .tl-files-collapse {
            overflow: hidden;
            height: 0;
            opacity: 0;
            transition: height 0.17s cubic-bezier(0.42, 0.0, 0.18, 1.0), opacity 0.125s cubic-bezier(0.42, 0.0, 0.2, 1.0);
        }
        .tl-assistant-footer:not(.open) > .tl-files-collapse:not(.animating) {
            display: none;
        }
        .tl-assistant-footer.open > .tl-files-collapse {
            height: auto;
            opacity: 1;
        }
        .tl-assistant-footer.open > .tl-files-collapse:not(.animating),
        .tl-assistant-footer.open > .tl-files-collapse:not(.animating) > .tl-collapse-inner {
            overflow: visible;
        }
        .tl-footer-bar {
            display: flex;
            align-items: center;
            min-height: 22px;
            gap: 6px 8px;
            flex-wrap: wrap;
        }
        .tl-worked-lbl {
            font-size: 11.5px;
            color: var(--dif-text3);
        }
        .tl-files-pill {
            appearance: none;
            display: inline-flex;
            align-items: center;
            gap: 5px;
            padding: 3px 8px;
            border-radius: 999px;
            background: var(--dif-glass-chip-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.7px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            font-size: 11px;
            font-weight: 500;
            color: var(--dif-text2);
            cursor: pointer;
        }
        .tl-files-pill:hover { background: var(--dif-hover); }
        .tl-footer-actions {
            display: flex;
            align-items: center;
            gap: 4px;
            opacity: 0;
            pointer-events: none;
            transition: opacity 0.15s ease-out;
        }
        .tl-assistant-footer:hover .tl-footer-actions,
        .tl-assistant-footer:focus-within .tl-footer-actions { opacity: 1; pointer-events: auto; }
        .tl-footer-btn {
            appearance: none;
            display: inline-flex;
            align-items: center;
            gap: 4px;
            border: none;
            background: color-mix(in srgb, var(--dif-hover) 65%, transparent);
            color: var(--dif-text2);
            font-family: -apple-system, sans-serif;
            font-size: 11px;
            font-weight: 500;
            padding: 3.5px 7px;
            border-radius: 5px;
            cursor: pointer;
        }
        .tl-footer-btn.accent { color: var(--dif-accent); }
        .tl-footer-btn:hover { background: var(--dif-hover); color: var(--dif-text); }
        .tl-changed-grid-wrap { display: flex; flex-direction: column; align-items: flex-start; gap: 6px; padding-top: 10px; }
        .tl-changed-grid { display: flex; flex-wrap: wrap; gap: 6px; }
        .tl-changed-chip {
            appearance: none;
            display: inline-flex;
            align-items: center;
            gap: 5px;
            padding: 4px 7.5px;
            border-radius: 6px;
            background: var(--dif-glass-chip-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.7px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            font-family: var(--md-code-font);
            font-size: 10.5px;
            color: var(--dif-text);
            cursor: pointer;
        }
        .tl-changed-chip:hover { background: var(--dif-hover); }
        .tl-file-status { font-size: 9.5px; font-weight: 700; }
        .tl-file-status.added { color: var(--dif-added); }
        .tl-file-status.deleted { color: var(--dif-removed); }
        .tl-file-status.renamed { color: #4EC9B0; }
        .tl-file-status.modified { color: var(--dif-accent); }
        .tl-show-more-files {
            appearance: none;
            padding: 3.5px 8px;
            border-radius: 6px;
            background: var(--dif-glass-chip-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.7px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            font-size: 11px;
            font-weight: 500;
            color: var(--dif-text2);
            cursor: pointer;
        }

        /* Panel-Formatted Mode (perf-fix-and-optimize style with Frosted Liquid Glass / Pure Flat switchable surfaces; user bubble stays identical to text mode) */
        #dif-tl-root.tl-style-panels .tl-req-card.pending {
            background: var(--dif-panel-approval-pending-bg);
            border-color: var(--dif-panel-approval-pending-border);
            box-shadow: var(--dif-panel-shadow);
        }
        #dif-tl-root.tl-style-panels .tl-req-card.resolved {
            background: var(--dif-panel-approval-resolved-bg);
            box-shadow: var(--dif-panel-shadow);
        }
        #dif-tl-root.tl-style-panels .tl-status-note:not(.error) {
            background: var(--dif-panel-status-bg);
            box-shadow: var(--dif-panel-shadow);
        }
        #dif-tl-root.tl-style-panels .tl-files-pill {
            background: var(--dif-panel-changed-bg);
            border-color: var(--dif-panel-changed-border);
        }
        .tl-changed-chip.modified {
            background: color-mix(in srgb, var(--dif-accent) 13%, var(--dif-glass-chip-bg));
            border-color: color-mix(in srgb, var(--dif-accent) 28%, var(--dif-glass-border));
        }
        .tl-changed-chip.modified:hover {
            background: color-mix(in srgb, var(--dif-accent) 20%, var(--dif-glass-chip-bg));
        }
        .tl-changed-chip.deleted {
            background: color-mix(in srgb, var(--dif-removed) 13%, var(--dif-glass-chip-bg));
            border-color: color-mix(in srgb, var(--dif-removed) 28%, var(--dif-glass-border));
        }
        .tl-changed-chip.deleted:hover {
            background: color-mix(in srgb, var(--dif-removed) 20%, var(--dif-glass-chip-bg));
        }
        .tl-changed-chip.added {
            background: color-mix(in srgb, var(--dif-added) 13%, var(--dif-glass-chip-bg));
            border-color: color-mix(in srgb, var(--dif-added) 28%, var(--dif-glass-border));
        }
        .tl-changed-chip.added:hover {
            background: color-mix(in srgb, var(--dif-added) 20%, var(--dif-glass-chip-bg));
        }
        .tl-changed-chip.renamed {
            background: color-mix(in srgb, #4EC9B0 13%, var(--dif-glass-chip-bg));
            border-color: color-mix(in srgb, #4EC9B0 28%, var(--dif-glass-border));
        }
        .tl-changed-chip.renamed:hover {
            background: color-mix(in srgb, #4EC9B0 20%, var(--dif-glass-chip-bg));
        }
        #dif-tl-root.tl-style-panels .tl-subagent-group {
            background: var(--dif-panel-subagent-bg);
            border-color: var(--dif-panel-subagent-border);
            box-shadow: var(--dif-panel-shadow);
        }
        #dif-tl-root.tl-style-panels .tl-subagent-group.running {
            background: var(--dif-panel-subagent-running-bg);
            border-color: var(--dif-panel-subagent-running-border);
        }
        #dif-tl-root.tl-style-panels .tl-subagent-card.embedded {
            border-radius: 10px;
            background: var(--dif-panel-subagent-card-bg);
            border-color: var(--dif-panel-subagent-card-border);
            box-shadow: none;
        }
        #dif-tl-root.tl-style-panels .tl-subagent-card.embedded.running {
            background: var(--dif-panel-subagent-card-bg);
            border-color: var(--dif-panel-subagent-running-border);
        }
        #dif-tl-root.tl-style-panels .tl-subagent-card.standalone {
            border-radius: 11px;
            background: var(--dif-panel-subagent-bg);
            backdrop-filter: var(--dif-glass-blur);
            -webkit-backdrop-filter: var(--dif-glass-blur);
            border-color: var(--dif-panel-subagent-border);
            box-shadow: var(--dif-panel-shadow);
        }
        #dif-tl-root.tl-style-panels .tl-subagent-card.standalone.running {
            background: var(--dif-panel-subagent-running-bg);
            border-color: var(--dif-panel-subagent-running-border);
        }
        #dif-tl-root.tl-style-panels .tl-subagent-card:hover {
            border-color: color-mix(in srgb, var(--dif-accent) 45%, transparent);
        }
        .tl-subagent-card.animating,
        .tl-subagent-group.animating,
        .tl-p-panel.animating,
        .tl-p-tool-well.animating,
        .tl-p-tool-item.animating {
            backdrop-filter: none !important;
            -webkit-backdrop-filter: none !important;
            will-change: height;
        }
        .tl-p-sub-pill {
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 10px;
            font-weight: 600;
            padding: 2px 6px;
            border-radius: 999px;
            white-space: nowrap;
        }
        .tl-p-sub-preview {
            display: inline-flex;
            align-items: center;
            gap: 2px;
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 10.5px;
            font-weight: 500;
            color: var(--dif-text2);
            white-space: nowrap;
            transition: color 0.12s ease;
        }
        .tl-sub-hdr:hover .tl-p-sub-preview {
            color: var(--dif-accent);
        }
        .tl-p-sub-snippet {
            appearance: none;
            width: calc(100% - 12px);
            margin: 0 6px 6px 6px;
            padding: 5.5px 8px;
            border-radius: 7px;
            border: 0.75px solid transparent;
            background: color-mix(in srgb, var(--dif-text) 3.5%, transparent);
            display: flex;
            align-items: flex-start;
            gap: 6px;
            text-align: left;
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            cursor: pointer;
            transition: background 0.12s ease, border-color 0.12s ease;
        }
        .tl-p-sub-snippet:hover {
            background: color-mix(in srgb, var(--dif-accent) 11%, transparent);
            border-color: color-mix(in srgb, var(--dif-accent) 36%, transparent);
        }
        .tl-p-sub-snippet-txt {
            flex: 1 1 auto;
            min-width: 0;
            font-size: 11px;
            line-height: 1.4;
            color: var(--dif-text2);
            display: -webkit-box;
            -webkit-line-clamp: 2;
            -webkit-box-orient: vertical;
            overflow: hidden;
        }
        .tl-p-sub-snippet.error .tl-p-sub-snippet-txt {
            color: var(--dif-removed);
        }
        .tl-p-sub-snippet-icon {
            flex: 0 0 auto;
            color: var(--dif-accent);
            opacity: 0;
            padding-top: 1px;
            transition: opacity 0.12s ease;
        }
        .tl-p-sub-snippet:hover .tl-p-sub-snippet-icon {
            opacity: 1;
        }

        /* Panel Activity / Tool / Fold Cards */
        .tl-p-panel {
            border-radius: 10px;
            overflow: hidden;
            background: var(--dif-panel-activity-bg);
            backdrop-filter: var(--dif-glass-blur);
            -webkit-backdrop-filter: var(--dif-glass-blur);
            border: 0.75px solid var(--dif-panel-activity-border);
            box-shadow: var(--dif-panel-shadow);
        }
        .tl-p-panel.tone-thinking {
            background: var(--dif-panel-thinking-bg);
            border-color: var(--dif-panel-thinking-border);
        }
        .tl-p-panel.tone-thinking > .tl-p-hdr:hover {
            background: var(--dif-panel-thinking-hdr);
        }
        .tl-p-panel.tone-tool {
            background: var(--dif-panel-tool-bg);
            border-color: var(--dif-panel-tool-border);
        }
        .tl-p-panel.tone-running {
            background: var(--dif-panel-tool-running-bg);
            border-color: var(--dif-panel-tool-running-border);
        }
        .tl-p-panel.tone-error {
            background: var(--dif-panel-tool-error-bg);
            border-color: var(--dif-panel-tool-error-border);
        }
        .tl-p-hdr {
            appearance: none;
            width: 100%;
            border: none;
            background: transparent;
            display: flex;
            align-items: center;
            gap: 8px;
            padding: 7px 10px;
            text-align: left;
            cursor: pointer;
            transition: background 0.12s ease;
        }
        .tl-p-hdr:hover {
            background: var(--dif-panel-activity-hdr);
        }
        .tl-p-badge-stack {
            display: inline-flex;
            align-items: center;
            flex: 0 0 auto;
        }
        .tl-p-badge {
            width: 20px;
            height: 20px;
            border-radius: 999px;
            display: inline-flex;
            align-items: center;
            justify-content: center;
            position: relative;
            margin-left: -6px;
            color: var(--badge-tint);
            background: color-mix(in srgb, var(--badge-tint) 20%, var(--dif-panel));
            border: 1.2px solid rgba(255,255,255,0.18);
        }
        .tl-p-badge:first-child { margin-left: 0; }
        @media (prefers-color-scheme: light) {
            .tl-p-badge { border-color: rgba(15,23,42,0.12); }
        }
        .tl-p-fold-icon {
            display: inline-flex;
            color: var(--dif-text3);
            flex: 0 0 auto;
        }
        .tl-p-tool-lead {
            display: inline-flex;
            color: var(--dif-accent);
            flex: 0 0 auto;
        }
        .tl-p-panel.tone-error .tl-p-tool-lead { color: var(--dif-removed); }
        .tl-p-panel.tone-running .tl-p-tool-lead { color: var(--dif-orange); }
        .tl-p-summary {
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 11.5px;
            font-weight: 500;
            color: var(--dif-text2);
            white-space: nowrap;
            overflow: hidden;
            text-overflow: ellipsis;
            min-width: 0;
        }
        .tl-p-summary.strong { color: var(--dif-text); }
        .tl-p-overflow {
            font-family: var(--md-code-font);
            font-size: 9.5px;
            font-weight: 600;
            color: var(--dif-text3);
            padding: 1px 5px;
            border-radius: 999px;
            background: var(--dif-glass-chip-bg);
            border: 0.7px solid var(--dif-glass-border);
            flex: 0 0 auto;
        }
        .tl-p-dur {
            font-family: var(--md-code-font);
            font-size: 10px;
            color: var(--dif-text3);
            white-space: nowrap;
            flex: 0 0 auto;
        }
        .tl-p-dur-total {
            color: var(--dif-text2);
            font-weight: 550;
            font-variant-numeric: tabular-nums;
            min-width: 44px;
            text-align: right;
        }
        .tl-p-time-host,
        .tl-p-time-bar-group,
        .tl-p-time-icon {
            display: inline-flex;
            align-items: center;
            flex: 0 0 auto;
        }
        .tl-p-time-host { gap: 7px; }
        .tl-p-time-bar-group { gap: 4.5px; }
        .tl-p-time-icon {
            width: 11px;
            height: 11px;
            justify-content: center;
            opacity: 0.92;
        }
        .tl-p-time-icon.placeholder {
            visibility: hidden;
        }
        .tl-p-time-icon.think { color: var(--dif-accent); }
        .tl-p-time-icon.tool { color: var(--dif-added); }
        .tl-p-time-bar {
            width: 54px;
            height: 6px;
            border-radius: 999px;
            overflow: hidden;
            display: inline-flex;
            background: color-mix(in srgb, var(--dif-text) 8%, transparent);
            gap: 1.5px;
            flex: 0 0 auto;
        }
        .tl-p-time-bar-seg {
            height: 100%;
            min-width: 4px;
        }
        .tl-p-time-bar-seg.think {
            background: var(--dif-accent);
            border-radius: 999px 0 0 999px;
        }
        .tl-p-time-bar-seg.tool {
            background: var(--dif-added);
            border-radius: 0 999px 999px 0;
        }
        .tl-p-time-bar.single .tl-p-time-bar-seg {
            border-radius: 999px;
        }
        .tl-time-tooltip {
            position: fixed;
            top: 0;
            left: 0;
            z-index: 9999;
            min-width: 184px;
            padding: 8px 10px;
            border-radius: 8px;
            background: var(--dif-elevated);
            border: 0.75px solid var(--dif-border);
            box-shadow: 0 10px 26px rgba(0, 0, 0, 0.32), 0 1px 3px rgba(0, 0, 0, 0.16);
            color: var(--dif-text);
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 11px;
            line-height: 1.45;
            pointer-events: none;
            opacity: 0;
            visibility: hidden;
            transform: translateY(3px);
            transition: opacity 0.13s ease, transform 0.13s ease, visibility 0.13s ease;
            white-space: nowrap;
        }
        @media (prefers-color-scheme: light) {
            .tl-time-tooltip {
                box-shadow: 0 10px 24px rgba(15, 23, 42, 0.12), 0 1px 3px rgba(15, 23, 42, 0.08);
            }
        }
        .tl-time-tooltip.visible {
            opacity: 1;
            visibility: visible;
            transform: translateY(0);
        }
        .tl-time-tooltip.below {
            transform: translateY(-3px);
        }
        .tl-time-tooltip.below.visible {
            transform: translateY(0);
        }
        .tl-tt-row {
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: 16px;
        }
        .tl-tt-row + .tl-tt-row { margin-top: 3px; }
        .tl-tt-label {
            display: inline-flex;
            align-items: center;
            gap: 6px;
            color: var(--dif-text2);
        }
        .tl-tt-dot {
            width: 7px;
            height: 7px;
            border-radius: 999px;
            display: inline-block;
            flex: 0 0 auto;
        }
        .tl-tt-dot.think { background: var(--dif-accent); }
        .tl-tt-dot.tool { background: var(--dif-added); }
        .tl-tt-val {
            font-family: var(--md-code-font);
            font-weight: 550;
            color: var(--dif-text);
        }
        .tl-tt-pct {
            color: var(--dif-text3);
            font-weight: 400;
            margin-left: 5px;
        }
        .tl-tt-divider {
            height: 1px;
            background: var(--dif-hairline);
            margin: 5px 0;
        }
        .tl-p-chevron {
            color: var(--dif-text3);
            flex: 0 0 auto;
            transition: transform 0.14s cubic-bezier(0.22, 1, 0.36, 1);
        }
        .tl-p-panel.open > .tl-p-hdr .tl-p-chevron,
        .tl-p-think.open > .tl-p-think-pill .tl-p-chevron,
        .tl-p-tool-well.open > .tl-p-tool-hdr .tl-p-chevron,
        .tl-p-tool-item.open > .tl-p-tool-hdr .tl-p-chevron,
        .tl-p-output-wrap.open > .tl-p-output-toggle .tl-p-chevron {
            transform: rotate(90deg);
        }
        .tl-p-collapse,
        .tl-p-think-collapse,
        .tl-p-tool-collapse,
        .tl-p-output-collapse {
            overflow: hidden;
            height: 0;
            opacity: 0;
            transition: height 0.17s cubic-bezier(0.42, 0.0, 0.18, 1.0), opacity 0.125s cubic-bezier(0.42, 0.0, 0.2, 1.0);
        }
        .tl-p-panel:not(.open) > .tl-p-collapse:not(.animating),
        .tl-p-think:not(.open) > .tl-p-think-collapse:not(.animating),
        .tl-p-tool-well:not(.open) > .tl-p-tool-collapse:not(.animating),
        .tl-p-tool-item:not(.open) > .tl-p-tool-collapse:not(.animating),
        .tl-p-output-wrap:not(.open) > .tl-p-output-collapse:not(.animating) {
            display: none;
        }
        .tl-p-panel.open > .tl-p-collapse,
        .tl-p-think.open > .tl-p-think-collapse,
        .tl-p-tool-well.open > .tl-p-tool-collapse,
        .tl-p-tool-item.open > .tl-p-tool-collapse,
        .tl-p-output-wrap.open > .tl-p-output-collapse {
            height: auto;
            opacity: 1;
        }
        .tl-p-body {
            border-top: 0.75px solid var(--dif-hairline);
            padding: 8px;
            display: flex;
            flex-direction: column;
            gap: 6px;
        }

        /* Panel Thinking Card */
        .tl-p-think-pill {
            appearance: none;
            display: inline-flex;
            align-items: center;
            gap: 6px;
            padding: 4px 8px;
            border-radius: 999px;
            background: var(--dif-panel-thinking-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.75px solid var(--dif-panel-thinking-border);
            box-shadow: var(--dif-glass-shadow-sm);
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 11.5px;
            font-weight: 500;
            color: var(--dif-text2);
            cursor: pointer;
            transition: background 0.12s ease, border-color 0.12s ease;
        }
        .tl-p-think-pill:hover {
            background: color-mix(in srgb, var(--dif-panel-thinking-hdr) 70%, var(--dif-panel-thinking-bg));
        }
        .tl-p-think-icon {
            display: inline-flex;
            color: var(--dif-text3);
            opacity: 1;
        }
        .tl-p-think-title {
            color: var(--dif-text2);
        }
        .tl-p-think-box {
            margin-top: 6px;
            padding: 10px;
            max-height: 220px;
            overflow: auto;
            border-radius: 8px;
            background: var(--dif-panel-thinking-body-bg);
            backdrop-filter: var(--dif-glass-blur-sm);
            -webkit-backdrop-filter: var(--dif-glass-blur-sm);
            border: 0.75px solid var(--dif-panel-thinking-border);
            box-shadow: var(--dif-glass-shadow-sm);
            font-family: var(--md-thinking-font);
            font-size: var(--md-thinking-size);
            font-weight: var(--md-thinking-weight);
            font-style: var(--md-thinking-style);
            text-shadow: var(--md-thinking-shadow);
            line-height: 1.5;
            color: var(--dif-text2);
            word-wrap: break-word;
            overflow-wrap: break-word;
        }
        .tl-p-think-box.live {
            border-color: color-mix(in srgb, var(--dif-text) 20%, var(--dif-glass-border));
        }

        /* Panel Tool Rows & Wells */
        .tl-p-row-sep {
            height: 0.5px;
            margin: 0 10px;
            background: color-mix(in srgb, var(--dif-hairline) 65%, transparent);
        }
        .tl-p-tool-well {
            border-radius: 8px;
            overflow: hidden;
            background: var(--dif-well-row-bg);
            border: 0.75px solid var(--dif-well-row-border);
        }
        .tl-p-tool-well.running {
            background: var(--dif-well-row-running-bg);
            border-color: var(--dif-well-row-running-border);
        }
        .tl-p-tool-well.error {
            background: var(--dif-well-row-error-bg);
            border-color: var(--dif-well-row-error-border);
        }
        .tl-p-tool-item.running {
            background: var(--dif-well-row-running-bg);
            box-shadow: inset 2.5px 0 0 color-mix(in srgb, var(--dif-orange) 78%, transparent);
        }
        .tl-p-tool-item.error {
            background: var(--dif-well-row-error-bg);
            box-shadow: inset 2.5px 0 0 color-mix(in srgb, var(--dif-removed) 78%, transparent);
        }
        .tl-p-tool-hdr {
            appearance: none;
            width: 100%;
            border: none;
            background: transparent;
            text-align: left;
            display: flex;
            align-items: center;
            gap: 7px;
            padding: 7px 10px;
            cursor: default;
        }
        .tl-p-tool-well > .tl-p-tool-hdr {
            padding: 6px 9px;
            gap: 6px;
        }
        .tl-p-tool-hdr.clickable { cursor: pointer; }
        .tl-p-tool-hdr.clickable:hover {
            background: color-mix(in srgb, var(--dif-hover) 55%, transparent);
        }
        .tl-p-tool-sym {
            display: inline-flex;
            flex: 0 0 auto;
        }
        .tl-p-tool-sym.accent { color: var(--dif-accent); }
        .tl-p-tool-sym.running { color: var(--dif-orange); }
        .tl-p-tool-sym.error { color: var(--dif-removed); }
        .tl-p-tool-sym.muted { color: var(--dif-text2); }
        .tl-p-tool-title {
            font-family: var(--md-tool-font);
            font-size: var(--md-tool-size);
            font-weight: 500;
            color: var(--dif-text);
            white-space: nowrap;
            overflow: hidden;
            text-overflow: ellipsis;
            min-width: 0;
        }
        .tl-p-tool-well.running .tl-p-tool-title,
        .tl-p-tool-item.running .tl-p-tool-title,
        .tl-p-panel.running > .tl-p-hdr .tl-p-summary {
            background: linear-gradient(90deg, color-mix(in srgb, var(--dif-text) 54%, transparent) 0%, color-mix(in srgb, var(--dif-text) 54%, transparent) 34%, var(--dif-text) 50%, color-mix(in srgb, var(--dif-text) 54%, transparent) 66%, color-mix(in srgb, var(--dif-text) 54%, transparent) 100%);
            background-size: 200% 100%;
            -webkit-background-clip: text;
            color: transparent;
            animation: tlShimmer 1.65s linear infinite;
        }
        .tl-p-kind-chip {
            font-family: var(--md-code-font);
            font-size: 9.5px;
            color: var(--dif-text3);
            padding: 1px 5px;
            border-radius: 4px;
            background: var(--dif-glass-chip-bg);
            border: 0.65px solid var(--dif-glass-border);
            flex: 0 0 auto;
        }
        .tl-p-status-running {
            display: inline-flex;
            align-items: center;
            gap: 4px;
            flex: 0 0 auto;
        }
        .tl-p-shimmer-orange {
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 10px;
            font-weight: 600;
            background: linear-gradient(90deg, color-mix(in srgb, var(--dif-orange) 52%, transparent) 0%, color-mix(in srgb, var(--dif-orange) 52%, transparent) 34%, var(--dif-orange) 50%, color-mix(in srgb, var(--dif-orange) 52%, transparent) 66%, color-mix(in srgb, var(--dif-orange) 52%, transparent) 100%);
            background-size: 200% 100%;
            -webkit-background-clip: text;
            color: transparent;
            animation: tlShimmer 1.65s linear infinite;
        }
        .tl-p-ok-icon { display: inline-flex; color: var(--dif-added); flex: 0 0 auto; }
        .tl-p-err-icon { display: inline-flex; color: var(--dif-removed); flex: 0 0 auto; }
        .tl-p-err-badge {
            display: inline-flex;
            align-items: center;
            gap: 3px;
            color: var(--dif-removed);
            flex: 0 0 auto;
        }
        .tl-p-err-code {
            font-family: var(--md-code-font);
            font-size: 9.5px;
            font-weight: 600;
            line-height: 1;
        }
        .tl-p-status-pill {
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 9.5px;
            font-weight: 600;
            padding: 1.5px 6px;
            border-radius: 999px;
            flex: 0 0 auto;
        }
        .tl-p-status-pill.warn {
            color: var(--dif-orange);
            background: color-mix(in srgb, var(--dif-orange) 15%, transparent);
        }
        .tl-p-status-pill.accent {
            color: var(--dif-accent);
            background: color-mix(in srgb, var(--dif-accent) 15%, transparent);
        }
        .tl-p-status-pill.muted {
            color: var(--dif-text3);
            background: color-mix(in srgb, var(--dif-text3) 14%, transparent);
        }
        .tl-p-tool-payload {
            padding: 0 10px 8px 10px;
            display: flex;
            flex-direction: column;
            gap: 5px;
        }
        .tl-p-tool-well > .tl-p-tool-collapse .tl-p-tool-payload {
            padding: 0 9px 8px 9px;
        }
        .tl-p-sec-lbl {
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 9.5px;
            font-weight: 600;
            color: var(--dif-text3);
            text-transform: uppercase;
            margin-top: 2px;
        }
        .tl-p-well-box {
            padding: 7px 9px;
            max-height: 220px;
            overflow: auto;
            border-radius: 7px;
            border: 0.75px solid var(--dif-glass-border);
        }
        .tl-p-well-box.input {
            background: var(--dif-well-input-bg);
            border-color: var(--dif-well-input-border);
        }
        .tl-p-well-box.output {
            background: var(--dif-well-output-bg);
            border-color: var(--dif-well-output-border);
        }
        .tl-p-well-box.error {
            background: var(--dif-well-error-bg);
            border-color: var(--dif-well-error-border);
        }
        .tl-p-pre {
            margin: 0;
            font-family: var(--md-tool-font);
            font-size: 10.5px;
            font-weight: var(--md-tool-weight);
            line-height: var(--md-code-line-height);
            color: var(--dif-text2);
            white-space: pre-wrap;
            word-break: break-word;
        }
        .tl-p-pre.error { color: var(--dif-removed); }
        .tl-p-output-toggle {
            appearance: none;
            border: none;
            background: transparent;
            padding: 2px 0;
            display: inline-flex;
            align-items: center;
            gap: 4px;
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 10.5px;
            font-weight: 500;
            color: var(--dif-text3);
            cursor: pointer;
        }
        .tl-p-output-toggle:hover { color: var(--dif-text2); }

        /* Panel Active Running Status Bar */
        .tl-p-running-bar {
            position: relative;
            z-index: 6;
            display: flex;
            align-items: center;
            gap: 6px;
            padding: 3.5px 8px;
            min-height: 22px;
            box-sizing: border-box;
            border-radius: 8px;
            background: var(--dif-glass-bg);
            backdrop-filter: var(--dif-glass-blur);
            -webkit-backdrop-filter: var(--dif-glass-blur);
            border: 0.75px solid var(--dif-glass-border);
            box-shadow: var(--dif-glass-shadow-sm);
            will-change: transform;
        }
        .tl-p-running-bar.is-pinned {
            position: fixed;
            z-index: 6;
        }
        .tl-p-run-orb {
            display: inline-flex;
            align-items: center;
            justify-content: center;
            flex: 0 0 auto;
        }
        .tl-p-run-label {
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 11px;
            line-height: 1.25;
            font-weight: 500;
            color: var(--dif-text2);
        }
        .tl-p-trace-pill {
            display: inline-flex;
            align-items: center;
            gap: 3px;
            padding: 0.5px 5px;
            border-radius: 999px;
            background: var(--dif-glass-chip-bg);
            border: 0.7px solid var(--dif-glass-border);
            font-family: var(--md-code-font);
            font-size: 9.5px;
            line-height: 1.15;
            color: var(--dif-text3);
        }
        .tl-p-trace-pill.ok .tl-p-trace-v {
            color: var(--dif-added);
        }
        .tl-p-trace-pill.out .tl-p-trace-v {
            color: var(--dif-text);
            font-variant-numeric: tabular-nums;
        }
        .tl-p-trace-pill.subagent {
            border-color: color-mix(in srgb, var(--dif-indigo, #6366f1) 28%, var(--dif-glass-border));
        }
        .tl-p-trace-pill.subagent .tl-p-trace-v {
            color: var(--dif-indigo, #818cf8);
            font-variant-numeric: tabular-nums;
        }
        .tl-p-liveness-pill {
            display: inline-flex;
            align-items: center;
            gap: 3px;
            padding: 0.5px 6px;
            border-radius: 999px;
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 9.5px;
            line-height: 1.15;
            font-weight: 600;
            font-variant-numeric: tabular-nums;
            flex: 0 0 auto;
        }
        .tl-p-liveness-pill.is-hidden {
            display: none;
        }
        .tl-p-liveness-pill.is-waiting-subagent {
            color: var(--dif-indigo, #818cf8);
            background: color-mix(in srgb, var(--dif-indigo, #818cf8) 13%, var(--dif-glass-chip-bg));
            border: 0.7px solid color-mix(in srgb, var(--dif-indigo, #818cf8) 34%, var(--dif-glass-border));
        }
        .tl-p-liveness-pill.is-waiting-command {
            color: var(--dif-accent, #38bdf8);
            background: color-mix(in srgb, var(--dif-accent, #38bdf8) 13%, var(--dif-glass-chip-bg));
            border: 0.7px solid color-mix(in srgb, var(--dif-accent, #38bdf8) 34%, var(--dif-glass-border));
        }
        .tl-p-liveness-pill.is-silent {
            color: var(--dif-orange);
            background: color-mix(in srgb, var(--dif-orange) 14%, var(--dif-glass-chip-bg));
            border: 0.7px solid color-mix(in srgb, var(--dif-orange) 36%, var(--dif-glass-border));
        }
        .tl-p-liveness-pill.is-stalled,
        .tl-p-liveness-pill.is-cancel-timeout {
            color: var(--dif-removed, #f87171);
            background: color-mix(in srgb, var(--dif-removed, #f87171) 14%, var(--dif-glass-chip-bg));
            border: 0.7px solid color-mix(in srgb, var(--dif-removed, #f87171) 38%, var(--dif-glass-border));
        }
        .tl-p-reconnect-btn {
            display: inline-flex;
            align-items: center;
            padding: 0.5px 7px;
            border-radius: 999px;
            border: 0.7px solid color-mix(in srgb, var(--dif-removed, #f87171) 45%, var(--dif-glass-border));
            background: color-mix(in srgb, var(--dif-removed, #f87171) 18%, var(--dif-glass-chip-bg));
            color: var(--dif-removed, #f87171);
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            font-size: 9.5px;
            line-height: 1.15;
            font-weight: 600;
            cursor: pointer;
            flex: 0 0 auto;
        }
        .tl-p-reconnect-btn:hover {
            background: color-mix(in srgb, var(--dif-removed, #f87171) 28%, var(--dif-glass-chip-bg));
        }
        .tl-p-reconnect-btn.is-hidden {
            display: none;
        }
        .tl-p-trace-k {
            opacity: 0.75;
        }
        .tl-p-trace-v {
            font-weight: 600;
            color: var(--dif-text2);
        }
        .tl-p-timer-pill {
            display: inline-flex;
            align-items: center;
            gap: 3px;
            padding: 1px 6px;
            border-radius: 999px;
            background: var(--dif-glass-chip-bg);
            border: 0.7px solid var(--dif-glass-border);
            font-family: var(--md-code-font);
            font-size: 9.5px;
            line-height: 1.15;
            font-weight: 500;
            color: var(--dif-text3);
            flex: 0 0 auto;
            font-variant-numeric: tabular-nums;
        }
        .tl-p-timer-pill.is-hidden {
            display: none;
        }
        .tl-p-timer-pill.is-tool-live {
            color: var(--dif-orange);
            background: color-mix(in srgb, var(--dif-orange) 12%, var(--dif-glass-chip-bg));
            border-color: color-mix(in srgb, var(--dif-orange) 30%, var(--dif-glass-border));
        }
        </style>
        </head>
        <body>
        <div id="dif-tl-root">
            <div id="dif-cite-hl-layer"></div>
            <div id="dif-jump-cite-hl-layer"></div>
            <div id="dif-tl-column"></div>
            <div id="dif-tl-bottom-spacer"></div>
            <div id="dif-tl-collapse-floor"></div>
        </div>
        <div id="dif-time-tooltip" class="tl-time-tooltip" role="tooltip" aria-hidden="true"></div>
        <script>\(AlmaWebCopyMenuHelper.sharedMarkdownActionHelpersJS)</script>
        <script>
        (function(){
            const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(Self.bridgeName);
            function post(payload) { if (bridge) bridge.postMessage(payload); }

            const rootEl = document.getElementById('dif-tl-root');
            const citeHlLayer = document.getElementById('dif-cite-hl-layer');
            const jumpCiteHlLayer = document.getElementById('dif-jump-cite-hl-layer');
            const col = document.getElementById('dif-tl-column');
            const spacer = document.getElementById('dif-tl-bottom-spacer');
            const collapseFloorEl = document.getElementById('dif-tl-collapse-floor');
            const rowsByKey = new Map();
            let collapseFloorH = 0;
            let activeCollapseAnchor = null;
            let deferCollapseAnchorApply = false;
            const animatedUserEntryIDs = new Set();
            const pendingUserEntryIDs = new Set();
            const pendingUserEntryFallbackTimers = new Set();
            let activeThreadID = '';
            let activeThreadGen = 0;
            let lastPostedContextTurnID = null;
            let initialPlacementGen = 0;
            let userDetached = false;
            let hideActivityTimeTooltip = function() {};
            let syncActivityTimeTooltipAfterPatch = function() {};
            let lastScrollTop = 0;
            let programmaticScrollUntil = 0;
            let metricsRaf = 0;
            let chaseRaf = 0;
            let chaseVel = 0;
            let chaseLastAt = 0;
            let lastProgMetricsAt = 0;
            let lastUserMetricsAt = 0;
            let lastNearReported = null;
            let lastResizeAt = 0;
            let lastUserInputScrollAt = 0;
            let geometryLayoutConfig = null;
            let chasePos = 0;
            let chaseTarget = 0;
            let chaseTargetDirty = false;
            window.__difIsChasingBottom = false;
            window.__difIsScrollingToBottom = false;
            const clippedRows = new Set();
            let savedSelectionRange = null;
            let savedSelectionRects = [];
            let isCitationAnnotating = false;
            let activeJumpCiteRange = null;
            let jumpCiteHoldTimer = 0;
            let jumpCiteClearTimer = 0;
            const recentCollapseMap = new Map();
            const activeCollapseSprings = new Map();
            let collapseSpringRaf = 0;
            const thinkRevealProgress = new Map();
            let thinkRevealRaf = 0;
            const thinkBoxChaseMap = new Map();
            let runningTimerInterval = 0;
            const spacerAnimState = {
                raf: 0,
                startTime: 0,
                durationMs: 200,
                fromH: 0,
                curH: 0,
                targetH: 0,
                initialized: false,
                lastToken: 0,
                wasScrollAtBottom: true
            };
            const runBarFlipState = {
                turnID: null,
                offsetY: 0,
                vel: 0,
                raf: 0,
                lastAt: 0,
                pinned: false,
                naturalH: 0
            };

            function evalAlmaEaseOut(t) {
                if (t <= 0) return 0;
                if (t >= 1) return 1;
                const x1 = 0.22, y1 = 1.0, x2 = 0.36, y2 = 1.0;
                let lo = 0, hi = 1, s = t;
                for (let i = 0; i < 8; i++) {
                    const inv = 1 - s;
                    const x = 3 * inv * inv * s * x1 + 3 * inv * s * s * x2 + s * s * s;
                    const err = x - t;
                    if (Math.abs(err) < 1e-4) break;
                    const dx = 3 * inv * inv * x1 + 6 * inv * s * (x2 - x1) + 3 * s * s * (1 - x2);
                    if (err > 0) hi = s; else lo = s;
                    if (Math.abs(dx) > 1e-5) {
                        const next = s - err / dx;
                        s = (next > lo && next < hi) ? next : (lo + hi) * 0.5;
                    } else {
                        s = (lo + hi) * 0.5;
                    }
                }
                const inv = 1 - s;
                return 3 * inv * inv * s * y1 + 3 * inv * s * s * y2 + s * s * s;
            }
            function setCollapseFloorHeight(nextH) {
                const clamped = nextH > 0.25 ? Math.ceil(nextH) : 0;
                collapseFloorH = clamped;
                if (collapseFloorEl) {
                    collapseFloorEl.style.height = clamped > 0 ? (clamped + 'px') : '0px';
                }
            }
            function naturalDocumentHeight() {
                return Math.max(0, (document.documentElement.scrollHeight || 0) - collapseFloorH);
            }
            function consumeCollapseFloorForGrowth(positiveDelta) {
                if (positiveDelta <= 0.25 || collapseFloorH <= 0.25) return 0;
                const consumed = Math.min(collapseFloorH, positiveDelta);
                setCollapseFloorHeight(collapseFloorH - consumed);
                return consumed;
            }
            function reclaimExcessCollapseFloor() {
                if (collapseFloorH <= 0.25) return;
                const viewH = window.innerHeight || 0;
                const curScrollY = window.scrollY || 0;
                const natDocH = naturalDocumentHeight();
                const neededFloor = Math.max(0, (curScrollY + viewH) - natDocH);
                if (neededFloor < collapseFloorH - 0.5) {
                    setCollapseFloorHeight(neededFloor);
                }
            }
            function resolveFirstLineTopInset() {
                const pad = parseFloat(col && col.style ? col.style.paddingTop : '14');
                return Number.isFinite(pad) && pad > 0 ? pad : 14;
            }
            function naturalContentBottomDocY() {
                if (!col) return 0;
                const r = col.getBoundingClientRect();
                return Math.max(0, (window.scrollY || 0) + r.bottom);
            }
            function remainingActiveCollapseShrink(excludeKey) {
                let total = 0;
                activeCollapseSprings.forEach(function(st, k) {
                    if (excludeKey && k === excludeKey) return;
                    if (st && st.box && st.box.isConnected && ((!st.isGrow && !st.open) || (st.isGrow && st.curH > st.targetH))) {
                        total += Math.max(0, st.curH - st.targetH);
                    }
                });
                return total;
            }
            function remainingActiveGrowExpansion() {
                let total = 0;
                activeCollapseSprings.forEach(function(st) {
                    if (st && st.open && st.box && st.box.isConnected) {
                        total += Math.max(0, st.targetH - st.curH);
                    }
                });
                return total;
            }
            function effectiveBottomChaseTarget(viewH, minY) {
                const shrink = remainingActiveCollapseShrink();
                const rawMax = Math.max(0, document.documentElement.scrollHeight - viewH);
                if (shrink <= 0.5) return rawMax;
                const grow = remainingActiveGrowExpansion();
                return Math.max(minY, Math.min(rawMax, Math.max(0, naturalDocumentHeight() - shrink + grow - viewH)));
            }
            function releaseCollapseAnchorIfLiveGrowth(viewH) {
                if (!activeCollapseAnchor || activeCollapseAnchor.isManual || userDetached) return false;
                const curNatNow = naturalDocumentHeight();
                const remShrinkNow = remainingActiveCollapseShrink();
                const remGrowNow = remainingActiveGrowExpansion();
                const curScrollNow = window.scrollY || 0;
                const viewBottomNow = curScrollNow + viewH;
                const curOverflowNow = curNatNow - viewBottomNow;
                const finalOverflow = (curNatNow - remShrinkNow + remGrowNow) - viewBottomNow;
                if (finalOverflow > 1.5 && (curOverflowNow >= -0.5 || (remGrowNow > 0.5 && curScrollNow <= 0.5))) {
                    activeCollapseAnchor = null;
                    setCollapseFloorHeight(0);
                    return true;
                }
                return false;
            }
            function shouldPinRunningBar(rowRect, effectiveBottomY, maxScroll) {
                return rowRect.bottom >= effectiveBottomY - 1
                    || (!activeCollapseAnchor && collapseFloorH <= 0.25 && maxScroll > 0.5);
            }
            function resolveCollapseHeaderEl(box) {
                if (!box) return null;
                if (box.classList && box.classList.contains('tl-p-output-collapse')) {
                    const outWrap = box.closest('.tl-p-output-wrap');
                    if (outWrap) return outWrap.querySelector(':scope > .tl-p-output-toggle') || outWrap;
                }
                if (box.classList && box.classList.contains('tl-p-tool-collapse')) {
                    const pTool = box.closest('[data-panel-tool-id]');
                    if (pTool) return pTool.querySelector(':scope > .tl-p-tool-hdr') || pTool;
                }
                if (box.classList && box.classList.contains('tl-tool-collapse')) {
                    const toolRow = box.closest('.tl-tool-row');
                    if (toolRow) return toolRow.querySelector(':scope > .tl-tool-hdr') || toolRow;
                }
                if (box.classList && box.classList.contains('tl-p-think-collapse')) {
                    const thinkCard = box.closest('.tl-p-think');
                    if (thinkCard) return thinkCard.querySelector(':scope > .tl-p-think-pill') || thinkCard;
                }
                if (box.classList && box.classList.contains('tl-p-collapse')) {
                    const pPanel = box.closest('.tl-p-panel');
                    if (pPanel) return pPanel.querySelector(':scope > .tl-p-hdr') || pPanel;
                }
                if (box.classList && box.classList.contains('tl-activity-body')) {
                    const cluster = box.closest('.tl-activity-cluster');
                    if (cluster) return cluster.querySelector(':scope > .tl-activity-hdr') || cluster;
                }
                const footer = box.closest('.tl-assistant-footer');
                if (footer) return footer.querySelector(':scope .tl-files-pill') || footer;
                const bubble = box.closest('.tl-user-bubble');
                if (bubble) return bubble.querySelector('[data-tl-action="toggle-full-prompt"]') || bubble;
                return box.previousElementSibling || box.parentElement;
            }
            function planCollapseAnchorForBox(box, headerEl, collapseKey, fromH, targetH, isManual, overrideHeaderStartTop, preserveExistingAnchor) {
                if (targetH >= fromH - 0.5) return null;
                const hdr = (headerEl && headerEl.isConnected) ? headerEl : resolveCollapseHeaderEl(box);
                if (!hdr || !hdr.isConnected) return null;
                if (preserveExistingAnchor) {
                    if (activeCollapseAnchor
                        && activeCollapseAnchor.springKey === collapseKey
                        && activeCollapseSprings.has(activeCollapseAnchor.springKey)) {
                        activeCollapseAnchor.boxEl = box;
                        activeCollapseAnchor.headerEl = hdr;
                        if (isManual) activeCollapseAnchor.isManual = true;
                    }
                    return activeCollapseAnchor;
                }
                const topInset = resolveFirstLineTopInset();
                const viewH = window.innerHeight || 0;
                const curScrollY = window.scrollY || 0;
                const hdrRect = hdr.getBoundingClientRect();
                const startTop = (typeof overrideHeaderStartTop === 'number' && Number.isFinite(overrideHeaderStartTop))
                    ? overrideHeaderStartTop
                    : hdrRect.top;
                if (!isManual && (userDetached || (viewH > 0 && startTop >= viewH - 0.5))) {
                    return activeCollapseAnchor;
                }
                initialPlacementGen++;
                if (isManual) {
                    userDetached = true;
                    unpinRunningBar();
                }
                if (activeCollapseAnchor
                    && activeCollapseAnchor.springKey
                    && activeCollapseSprings.has(activeCollapseAnchor.springKey)
                    && activeCollapseAnchor.springKey !== collapseKey
                    && activeCollapseAnchor.headerEl
                    && activeCollapseAnchor.headerEl.isConnected) {
                    const existingDocY = curScrollY + activeCollapseAnchor.headerEl.getBoundingClientRect().top;
                    const newDocY = curScrollY + startTop;
                    if (existingDocY <= newDocY + 0.5) {
                        if (isManual) stopBottomChase();
                        return activeCollapseAnchor;
                    }
                }
                stopBottomChase();
                const curDomH = box ? box.getBoundingClientRect().height : targetH;
                const remainingShrink = Math.max(0, curDomH - targetH) + remainingActiveCollapseShrink(collapseKey);
                const natContentBottomAfter = Math.max(0, naturalContentBottomDocY() - remainingShrink);
                const headerAboveViewport = startTop < (topInset - 0.5);
                const minRowH = Math.max(24, hdrRect.height || 32);
                const viewportWouldBeBlank = curScrollY > 0.5 && natContentBottomAfter < (curScrollY + minRowH) - 0.5;
                const anchorBottomEdge = !isManual && headerAboveViewport && !viewportWouldBeBlank;
                const alignHeader = !anchorBottomEdge && (headerAboveViewport || viewportWouldBeBlank);
                activeCollapseAnchor = {
                    boxEl: box,
                    headerEl: hdr,
                    springKey: collapseKey || '',
                    anchorBottomEdge: anchorBottomEdge,
                    alignHeader: alignHeader,
                    headerStartTop: startTop,
                    targetHeaderTop: alignHeader ? topInset : startTop,
                    fromH: fromH,
                    targetH: targetH,
                    isManual: !!isManual
                };
                return activeCollapseAnchor;
            }
            function clearCollapseAnchorForUserScroll() {
                activeCollapseAnchor = null;
                reclaimExcessCollapseFloor();
            }
            function detachFromBottomForUser(notifyMetrics) {
                userDetached = true;
                window.__difIsScrollingToBottom = false;
                clearCollapseAnchorForUserScroll();
                stopBottomChase();
                unpinRunningBar();
                if (notifyMetrics) scheduleMetrics();
            }
            function applyCollapseAnchorProgress(progress, shrunkPx) {
                if (!activeCollapseAnchor) return false;
                if (window.__difIsProgrammaticScrolling || (!activeCollapseAnchor.isManual && userDetached)) {
                    clearCollapseAnchorForUserScroll();
                    return false;
                }
                const hdr = activeCollapseAnchor.headerEl;
                if (!hdr || !hdr.isConnected) {
                    clearCollapseAnchorForUserScroll();
                    return false;
                }
                const p = Math.max(0, Math.min(1, progress));
                let desiredHdrTop = activeCollapseAnchor.headerStartTop;
                if (activeCollapseAnchor.anchorBottomEdge) {
                    const deltaH = (typeof shrunkPx === 'number' && Number.isFinite(shrunkPx))
                        ? Math.max(0, shrunkPx)
                        : Math.max(0, activeCollapseAnchor.fromH - activeCollapseAnchor.targetH) * p;
                    desiredHdrTop = activeCollapseAnchor.headerStartTop + deltaH;
                } else if (activeCollapseAnchor.alignHeader) {
                    desiredHdrTop = activeCollapseAnchor.headerStartTop + (activeCollapseAnchor.targetHeaderTop - activeCollapseAnchor.headerStartTop) * p;
                }
                const curScrollY = window.scrollY || 0;
                const hdrRect = hdr.getBoundingClientRect();
                const hdrDocY = curScrollY + hdrRect.top;
                const targetScrollY = Math.max(0, hdrDocY - desiredHdrTop);
                const viewH = window.innerHeight || 0;
                const natDocH = naturalDocumentHeight();
                const natMaxScroll = Math.max(0, natDocH - viewH);
                const neededFloor = Math.max(0, targetScrollY - natMaxScroll);
                setCollapseFloorHeight(neededFloor);
                const finalMaxScroll = Math.max(0, naturalDocumentHeight() + collapseFloorH - viewH);
                const clampedScrollY = Math.max(0, Math.min(finalMaxScroll, targetScrollY));
                if (Math.abs(clampedScrollY - curScrollY) > 0.1) {
                    lastScrollTop = clampedScrollY;
                    chasePos = clampedScrollY;
                    chaseTarget = clampedScrollY;
                    programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 180);
                    window.scrollTo({ top: clampedScrollY, behavior: 'auto' });
                }
                return true;
            }
            function syncActiveCollapseAnchor(anchorSt, isFinished) {
                if (!activeCollapseAnchor) return false;
                const baseFrom = activeCollapseAnchor.fromH;
                const baseTarget = activeCollapseAnchor.targetH;
                const resolvedSt = anchorSt !== undefined
                    ? anchorSt
                    : (activeCollapseAnchor.springKey ? activeCollapseSprings.get(activeCollapseAnchor.springKey) : null);
                const curH = (resolvedSt && !resolvedSt.isGrow && !isFinished) ? resolvedSt.curH : baseTarget;
                const shrunkPx = Math.max(0, baseFrom - curH);
                const span = baseFrom - baseTarget;
                const progress = span > 0.5 ? Math.max(0, Math.min(1, shrunkPx / span)) : 1;
                return applyCollapseAnchorProgress(progress, shrunkPx);
            }
            const USER_ENTRY_CLASSES = [
                'tl-user-enter-float',
                'tl-user-enter-handoff',
                'tl-user-enter-condense',
                'tl-user-enter-minimal'
            ];
            function applyPendingClassForTurn(turnID) {
                if (!turnID || !col) return;
                const nodes = col.querySelectorAll('.tl-user-wrap[data-turn-id="' + turnID + '"], .tl-p-running-bar[data-turn-id="' + turnID + '"]');
                if (!nodes || !nodes.length) return;
                nodes.forEach(function(el) {
                    el.classList.add('tl-user-enter-pending');
                });
            }
            function holdUserBubbleEntry(turnID) {
                if (!turnID || !col || animatedUserEntryIDs.has(turnID)) return;
                pendingUserEntryIDs.add(turnID);
                applyPendingClassForTurn(turnID);
            }
            function reapplyPendingUserBubbleEntries() {
                if (!pendingUserEntryIDs.size || !col) return;
                pendingUserEntryIDs.forEach(function(turnID) {
                    applyPendingClassForTurn(turnID);
                });
            }
            function clearPendingUserBubbleEntry(turnID, animateRunningBar) {
                if (!turnID) return;
                pendingUserEntryIDs.delete(turnID);
                if (!col) return;
                const nodes = col.querySelectorAll('.tl-user-enter-pending[data-turn-id="' + turnID + '"]');
                if (!nodes || !nodes.length) return;
                nodes.forEach(function(el) {
                    el.classList.remove('tl-user-enter-pending');
                    if (animateRunningBar && el.classList.contains('tl-p-running-bar')) {
                        el.classList.remove('tl-running-bar-reveal');
                        void el.offsetWidth;
                        el.classList.add('tl-running-bar-reveal');
                        setTimeout(function() {
                            el.classList.remove('tl-running-bar-reveal');
                        }, 240);
                    }
                });
            }
            function clearAllPendingUserBubbleEntries() {
                pendingUserEntryFallbackTimers.forEach(function(tid) {
                    clearTimeout(tid);
                });
                pendingUserEntryFallbackTimers.clear();
                pendingUserEntryIDs.clear();
                if (!col) return;
                const nodes = col.querySelectorAll('.tl-user-enter-pending');
                if (nodes && nodes.length) {
                    nodes.forEach(function(el) {
                        el.classList.remove('tl-user-enter-pending');
                    });
                }
            }
            function triggerUserBubbleEntry(turnID, entryClass) {
                if (!turnID || !col || animatedUserEntryIDs.has(turnID)) {
                    clearPendingUserBubbleEntry(turnID, false);
                    return;
                }
                const cls = (entryClass && USER_ENTRY_CLASSES.indexOf(entryClass) >= 0) ? entryClass : 'tl-user-enter-float';
                const wraps = col.querySelectorAll('.tl-user-wrap[data-turn-id="' + turnID + '"]');
                const wasPending = pendingUserEntryIDs.has(turnID);
                clearPendingUserBubbleEntry(turnID, wasPending);
                if (!wraps || !wraps.length) return;
                animatedUserEntryIDs.add(turnID);
                wraps.forEach(function(uw) {
                    USER_ENTRY_CLASSES.forEach(function(c) { uw.classList.remove(c); });
                    void uw.offsetWidth;
                    uw.classList.add(cls);
                    setTimeout(function() {
                        uw.classList.remove(cls);
                    }, 780);
                });
            }
            function stopSpacerAnim() {
                if (spacerAnimState.raf) {
                    cancelAnimationFrame(spacerAnimState.raf);
                    spacerAnimState.raf = 0;
                }
            }
            function stepSpacerAnim(now) {
                spacerAnimState.raf = 0;
                if (!spacer || !spacer.isConnected) {
                    return;
                }
                const earlySnap = document.hidden || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
                let isFinal = earlySnap;
                let nextH = spacerAnimState.targetH;
                if (!earlySnap) {
                    const elapsed = Math.max(0, now - spacerAnimState.startTime);
                    const dur = Math.max(1, spacerAnimState.durationMs || 200);
                    const rawT = Math.min(1, elapsed / dur);
                    isFinal = rawT >= 1;
                    if (!isFinal) {
                        const eased = evalAlmaEaseOut(rawT);
                        nextH = spacerAnimState.fromH + (spacerAnimState.targetH - spacerAnimState.fromH) * eased;
                    }
                }

                const prevDocH = document.documentElement.scrollHeight;
                const prevNatDocH = naturalDocumentHeight();
                const viewH = window.innerHeight || 0;
                const prevScrollY = window.scrollY || 0;
                const prevMaxScroll = Math.max(0, prevDocH - viewH);
                const prevDistFromBottom = Math.max(0, prevMaxScroll - prevScrollY);
                const wasAtBottom = !userDetached && prevDistFromBottom <= 2.5;
                const wasNearBottom = !userDetached && (wasAtBottom || chaseRaf !== 0 || !!window.__difIsChasingBottom || isNearBottomNow());

                spacerAnimState.curH = nextH;
                spacer.style.height = (isFinal ? nextH : nextH.toFixed(2)) + 'px';

                if (activeCollapseAnchor) {
                    syncActiveCollapseAnchor();
                } else if (collapseFloorH > 0.25) {
                    const newNatDocH = naturalDocumentHeight();
                    const natDelta = newNatDocH - prevNatDocH;
                    if (natDelta > 0.05) {
                        consumeCollapseFloorForGrowth(natDelta);
                    } else if (natDelta < -0.05 && (prevScrollY + viewH) > prevNatDocH - 0.5) {
                        const minFloor = Math.max(0, (prevScrollY + viewH) - newNatDocH);
                        if (minFloor > collapseFloorH) {
                            setCollapseFloorHeight(minFloor);
                        }
                    }
                } else {
                    const newDocH = document.documentElement.scrollHeight;
                    const deltaDocH = newDocH - prevDocH;
                    const newMaxScroll = Math.max(0, newDocH - viewH);
                    if (Math.abs(deltaDocH) > 0.05 && !window.__difIsScrollingToBottom) {
                        if (!userDetached && wasNearBottom) {
                            const desiredScrollY = wasAtBottom
                                ? newMaxScroll
                                : Math.max(0, Math.min(newMaxScroll, newMaxScroll - prevDistFromBottom));
                            if (chaseRaf) {
                                chasePos = Math.max(0, Math.min(newMaxScroll, chasePos + deltaDocH));
                                chaseTarget = newMaxScroll;
                                chaseTargetDirty = true;
                            }
                            if (Math.abs(desiredScrollY - (window.scrollY || 0)) > 0.1) {
                                lastScrollTop = desiredScrollY;
                                if (!chaseRaf) {
                                    chasePos = desiredScrollY;
                                    chaseTarget = newMaxScroll;
                                }
                                programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 180);
                                window.scrollTo({ top: desiredScrollY, behavior: 'auto' });
                            }
                        } else if (prevScrollY > newMaxScroll + 0.1) {
                            lastScrollTop = newMaxScroll;
                            chasePos = newMaxScroll;
                            chaseTarget = newMaxScroll;
                            programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 180);
                            window.scrollTo({ top: newMaxScroll, behavior: 'auto' });
                        }
                    }
                }
                syncRunningBarPinOnly();
                syncContentClipForPinnedBar();
                if (!isFinal) {
                    spacerAnimState.raf = requestAnimationFrame(stepSpacerAnim);
                } else {
                    scheduleMetrics();
                }
            }
            function startSpacerAnim(targetH, durationMs) {
                spacerAnimState.fromH = spacerAnimState.curH;
                spacerAnimState.targetH = targetH;
                spacerAnimState.durationMs = Math.max(16, durationMs || 200);
                spacerAnimState.startTime = performance.now();
                const docH = document.documentElement.scrollHeight;
                const viewH = window.innerHeight || 0;
                const maxScroll = Math.max(0, docH - viewH);
                const dist = Math.max(0, maxScroll - (window.scrollY || 0));
                spacerAnimState.wasScrollAtBottom = !userDetached && dist <= 2.5;
                if (!spacerAnimState.raf) {
                    spacerAnimState.raf = requestAnimationFrame(stepSpacerAnim);
                }
            }
            function clearContentClip() {
                if (!clippedRows.size) return;
                clippedRows.forEach(function(r) {
                    if (r && r.style) r.style.clipPath = '';
                });
                clippedRows.clear();
            }
            function syncContentClipForPinnedBar() {
                const bar = col.querySelector('.tl-p-running-bar');
                if (!bar) {
                    clearContentClip();
                    return;
                }
                const isPinned = !!(runBarFlipState.pinned && bar.classList.contains('is-pinned'));
                const hasUnpinnedLag = !isPinned && (runBarFlipState.offsetY || 0) < -0.5;
                if (!isPinned && !hasUnpinnedLag) {
                    clearContentClip();
                    return;
                }
                const runRow = bar.closest('.tl-row');
                if (!runRow) {
                    clearContentClip();
                    return;
                }
                let clipY = 0;
                if (isPinned) {
                    const spacerH = spacer ? spacer.getBoundingClientRect().height : 0;
                    const viewH = window.innerHeight || 0;
                    const barH = runBarFlipState.naturalH || bar.getBoundingClientRect().height || 22;
                    clipY = (viewH - spacerH - barH) + Math.min(0, runBarFlipState.offsetY || 0);
                } else {
                    clipY = bar.getBoundingClientRect().top;
                }
                const nextClipped = new Set();
                let cur = runRow.previousElementSibling;
                while (cur) {
                    const rect = cur.getBoundingClientRect();
                    if (rect.bottom <= clipY + 0.25) {
                        break;
                    }
                    if (rect.top >= clipY) {
                        cur.style.clipPath = 'inset(0px 0px 100% 0px)';
                    } else {
                        const cut = Math.max(0, rect.bottom - clipY);
                        cur.style.clipPath = 'inset(0px 0px ' + cut.toFixed(2) + 'px 0px)';
                    }
                    nextClipped.add(cur);
                    cur = cur.previousElementSibling;
                }
                clippedRows.forEach(function(r) {
                    if (!nextClipped.has(r) && r && r.style) {
                        r.style.clipPath = '';
                    }
                });
                clippedRows.clear();
                nextClipped.forEach(function(r) { clippedRows.add(r); });
            }
            function stopRunBarFlip() {
                if (runBarFlipState.raf) {
                    cancelAnimationFrame(runBarFlipState.raf);
                    runBarFlipState.raf = 0;
                }
                runBarFlipState.offsetY = 0;
                runBarFlipState.vel = 0;
            }
            function unpinRunningBar() {
                clearContentClip();
                const bar = col.querySelector('.tl-p-running-bar');
                const row = bar ? bar.closest('.tl-row') : col.querySelector('.tl-row-running-bar');
                if (row) {
                    row.style.minHeight = '';
                }
                if (bar && bar.classList.contains('is-pinned')) {
                    bar.classList.remove('is-pinned');
                    bar.style.left = '';
                    bar.style.width = '';
                    bar.style.bottom = '';
                }
                runBarFlipState.pinned = false;
            }
            function stepRunBarFlip(now) {
                runBarFlipState.raf = 0;
                const bar = col.querySelector('.tl-p-running-bar');
                if (!bar || !bar.isConnected) {
                    stopRunBarFlip();
                    return;
                }
                if (document.hidden || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches)) {
                    stopRunBarFlip();
                    bar.style.transform = '';
                    return;
                }
                const dt = Math.min(0.032, Math.max(0.001, (now - runBarFlipState.lastAt) * 0.001));
                runBarFlipState.lastAt = now;
                const omega = 22.0;
                const diff = -runBarFlipState.offsetY;
                if (Math.abs(diff) <= 0.45 && Math.abs(runBarFlipState.vel) < 10) {
                    runBarFlipState.offsetY = 0;
                    runBarFlipState.vel = 0;
                    bar.style.transform = '';
                    syncContentClipForPinnedBar();
                    return;
                }
                const accel = omega * omega * diff - 2.0 * omega * runBarFlipState.vel;
                runBarFlipState.vel += accel * dt;
                runBarFlipState.offsetY += runBarFlipState.vel * dt;
                bar.style.transform = 'translate3d(0,' + runBarFlipState.offsetY.toFixed(2) + 'px,0)';
                syncContentClipForPinnedBar();
                runBarFlipState.raf = requestAnimationFrame(stepRunBarFlip);
            }
            function startRunBarFlip() {
                const bar = col.querySelector('.tl-p-running-bar');
                if (!bar) { stopRunBarFlip(); return; }
                if (document.hidden || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches)) {
                    stopRunBarFlip();
                    bar.style.transform = '';
                    return;
                }
                bar.style.transform = 'translate3d(0,' + runBarFlipState.offsetY.toFixed(2) + 'px,0)';
                if (!runBarFlipState.raf) {
                    runBarFlipState.lastAt = performance.now();
                    runBarFlipState.raf = requestAnimationFrame(stepRunBarFlip);
                }
            }
            function syncRunningBarPinOnly() {
                const bar = col.querySelector('.tl-p-running-bar');
                if (!bar) {
                    unpinRunningBar();
                    return;
                }
                const row = bar.closest('.tl-row');
                if (!row) return;
                const barRowKey = row.getAttribute('data-row-key') || '';
                if (barRowKey && activeCollapseSprings.has('grow-row:' + barRowKey)) {
                    unpinRunningBar();
                    return;
                }
                const spacerH = spacer ? spacer.getBoundingClientRect().height : 0;
                const viewH = window.innerHeight || 0;
                const effectiveBottomY = viewH - spacerH;
                const docH = naturalDocumentHeight();
                const maxScroll = Math.max(0, docH - viewH);
                const rowRect = row.getBoundingClientRect();
                const curScrollY = window.scrollY || 0;
                const nearBottomAfterCollapse = ((docH - remainingActiveCollapseShrink()) - (curScrollY + viewH)) <= 48;
                const nearBottom = !userDetached && (isNearBottomNow() || nearBottomAfterCollapse || chaseRaf !== 0 || !!window.__difIsChasingBottom || !!window.__difIsScrollingToBottom);
                const shouldPin = nearBottom && viewH > 0 && shouldPinRunningBar(rowRect, effectiveBottomY, maxScroll);
                if (shouldPin) {
                    const wasPinned = runBarFlipState.pinned;
                    const prevVisualTop = !wasPinned ? bar.getBoundingClientRect().top : 0;
                    if (!wasPinned) {
                        const natH = bar.getBoundingClientRect().height || runBarFlipState.naturalH || 22;
                        runBarFlipState.naturalH = natH;
                        const rowPadTop = parseFloat(row.style.paddingTop || '0') || 0;
                        row.style.minHeight = (rowPadTop + natH).toFixed(1) + 'px';
                    } else if (runBarFlipState.naturalH > 0) {
                        const rowPadTop = parseFloat(row.style.paddingTop || '0') || 0;
                        row.style.minHeight = (rowPadTop + runBarFlipState.naturalH).toFixed(1) + 'px';
                    }
                    const colRect = col.getBoundingClientRect();
                    bar.classList.add('is-pinned');
                    bar.style.left = colRect.left.toFixed(1) + 'px';
                    bar.style.width = colRect.width.toFixed(1) + 'px';
                    bar.style.bottom = spacerH.toFixed(1) + 'px';
                    runBarFlipState.pinned = true;
                    if (!wasPinned) {
                        const barH = runBarFlipState.naturalH || bar.getBoundingClientRect().height || 22;
                        const targetTop = effectiveBottomY - barH;
                        const shift = targetTop - prevVisualTop;
                        if (activeCollapseSprings.size === 0 && (Math.abs(shift) > 0.8 || runBarFlipState.raf)) {
                            runBarFlipState.offsetY = prevVisualTop - targetTop;
                            startRunBarFlip();
                        } else {
                            stopRunBarFlip();
                            bar.style.transform = '';
                        }
                    }
                    syncContentClipForPinnedBar();
                } else {
                    if (runBarFlipState.pinned) {
                        const prevVisualTop = bar.getBoundingClientRect().top;
                        unpinRunningBar();
                        bar.style.transform = '';
                        if (!userDetached && activeCollapseSprings.size === 0) {
                            const natTop = bar.getBoundingClientRect().top;
                            const delta = prevVisualTop - natTop;
                            if (Math.abs(delta) > 0.6 || runBarFlipState.raf) {
                                runBarFlipState.offsetY = delta;
                                startRunBarFlip();
                            } else {
                                stopRunBarFlip();
                            }
                        } else {
                            stopRunBarFlip();
                        }
                    } else {
                        unpinRunningBar();
                    }
                    syncContentClipForPinnedBar();
                }
            }
            function syncRunningBarLayout(prevBarInfo, allowPin, resetMotion) {
                const bar = col.querySelector('.tl-p-running-bar');
                if (!bar) {
                    stopRunBarFlip();
                    clearContentClip();
                    runBarFlipState.turnID = null;
                    runBarFlipState.pinned = false;
                    runBarFlipState.naturalH = 0;
                    return;
                }
                const row = bar.closest('.tl-row');
                if (!row) return;
                const turnID = bar.getAttribute('data-turn-id') || '';
                const barRowKey = row.getAttribute('data-row-key') || '';
                if (barRowKey && activeCollapseSprings.has('grow-row:' + barRowKey)) {
                    stopRunBarFlip();
                    unpinRunningBar();
                    runBarFlipState.turnID = turnID;
                    return;
                }
                const isScrollingNav = !!window.__difIsScrollingToBottom || !!window.__difIsProgrammaticScrolling;
                const sameTurn = !resetMotion && !isScrollingNav && !!prevBarInfo && prevBarInfo.turnID === turnID && runBarFlipState.turnID === turnID;
                if (!sameTurn) {
                    stopRunBarFlip();
                    runBarFlipState.turnID = turnID;
                    unpinRunningBar();
                }
                if (bar.classList.contains('is-pinned')) {
                    if (!runBarFlipState.naturalH) runBarFlipState.naturalH = bar.getBoundingClientRect().height || 22;
                } else {
                    bar.style.transform = '';
                    const h = bar.getBoundingClientRect().height;
                    if (h > 0) runBarFlipState.naturalH = h;
                }
                const barH = runBarFlipState.naturalH || bar.getBoundingClientRect().height || 22;
                const spacerH = spacer ? spacer.getBoundingClientRect().height : 0;
                const viewH = window.innerHeight || 0;
                const effectiveBottomY = viewH - spacerH;
                const docH = naturalDocumentHeight();
                const maxScroll = Math.max(0, docH - viewH);
                const rowRect = row.getBoundingClientRect();
                const shouldPin = !userDetached && !!allowPin && viewH > 0 && shouldPinRunningBar(rowRect, effectiveBottomY, maxScroll);

                if (shouldPin) {
                    const rowPadTop = parseFloat(row.style.paddingTop || '0') || 0;
                    row.style.minHeight = (rowPadTop + barH).toFixed(1) + 'px';
                    const colRect = col.getBoundingClientRect();
                    bar.classList.add('is-pinned');
                    bar.style.left = colRect.left.toFixed(1) + 'px';
                    bar.style.width = colRect.width.toFixed(1) + 'px';
                    bar.style.bottom = spacerH.toFixed(1) + 'px';
                    runBarFlipState.pinned = true;
                    const targetTop = effectiveBottomY - barH;
                    if (sameTurn && activeCollapseSprings.size === 0) {
                        const shift = targetTop - prevBarInfo.visualTop;
                        if ((Math.abs(shift) > 0.8 && !prevBarInfo.wasPinned) || runBarFlipState.raf) {
                            runBarFlipState.offsetY = prevBarInfo.visualTop - targetTop;
                            startRunBarFlip();
                        } else {
                            stopRunBarFlip();
                            bar.style.transform = '';
                        }
                    } else {
                        stopRunBarFlip();
                        bar.style.transform = '';
                    }
                    syncContentClipForPinnedBar();
                } else {
                    unpinRunningBar();
                    bar.style.transform = '';
                    if (sameTurn && !userDetached && activeCollapseSprings.size === 0) {
                        const natTop = bar.getBoundingClientRect().top;
                        const delta = prevBarInfo.visualTop - natTop;
                        if (Math.abs(delta) > 0.6 && Math.abs(delta) <= 120) {
                            runBarFlipState.offsetY = delta;
                            startRunBarFlip();
                        } else {
                            stopRunBarFlip();
                        }
                    } else {
                        stopRunBarFlip();
                    }
                    syncContentClipForPinnedBar();
                }
            }

            function formatElapsedClient(sec) {
                const s = Math.max(0, Math.floor(sec));
                if (s < 60) return s + 's';
                const h = Math.floor(s / 3600);
                const m = Math.floor((s % 3600) / 60);
                const r = s % 60;
                const rStr = r < 10 ? '0' + r : '' + r;
                if (h > 0) {
                    const mStr = m < 10 ? '0' + m : '' + m;
                    return h + 'h ' + mStr + 'm ' + rStr + 's';
                }
                return m + 'm ' + rStr + 's';
            }
            let almaHostSuspended = false;
            function isTimelineSuspended() {
                return document.hidden || almaHostSuspended;
            }
            function updateRunningTimerNodes() {
                if (isTimelineSuspended()) return false;
                const pills = document.querySelectorAll('.tl-p-timer-pill[data-started-at-ms]');
                const bars = document.querySelectorAll('.tl-p-running-bar[data-last-activity-ms]');
                if (!pills.length && !bars.length) return false;
                const nowMs = Date.now();
                pills.forEach(function(pill) {
                    const startMs = parseFloat(pill.getAttribute('data-started-at-ms') || '0');
                    const minElapsedMs = parseFloat(pill.getAttribute('data-min-elapsed-ms') || '0');
                    const elapsedMs = Math.max(0, nowMs - startMs);
                    const isVisible = startMs > 0 && (minElapsedMs <= 0 || elapsedMs > minElapsedMs);
                    pill.classList.toggle('is-hidden', !isVisible);
                    const valEl = pill.querySelector('.tl-p-timer-val');
                    if (valEl && isVisible) {
                        valEl.textContent = formatElapsedClient(elapsedMs / 1000);
                    }
                });
                bars.forEach(function(bar) {
                    const livePill = bar.querySelector('.tl-p-liveness-pill');
                    const reconnectBtn = bar.querySelector('.tl-p-reconnect-btn');
                    if (!livePill) return;
                    const lastActMs = parseFloat(bar.getAttribute('data-last-activity-ms') || '0');
                    const lastMainActMs = parseFloat(bar.getAttribute('data-last-main-activity-ms') || '0') || lastActMs;
                    const lastSubActMs = parseFloat(bar.getAttribute('data-last-subagent-activity-ms') || '0');
                    const activeSubagents = parseInt(bar.getAttribute('data-active-subagents') || '0', 10) || 0;
                    const subagentHasActiveCommand = bar.getAttribute('data-subagent-has-active-command') === '1';
                    const activeCommands = parseInt(bar.getAttribute('data-active-commands') || '0', 10) || 0;
                    const activeCommandSinceMs = parseFloat(bar.getAttribute('data-active-command-since-ms') || '0');
                    const waitingApproval = bar.getAttribute('data-waiting-approval') === '1';
                    const cancelingSinceMs = parseFloat(bar.getAttribute('data-canceling-since-ms') || '0');
                    const silentSec = lastActMs > 0 ? Math.max(0, Math.floor((nowMs - lastActMs) / 1000)) : 0;
                    const mainSilentSec = lastMainActMs > 0 ? Math.max(0, Math.floor((nowMs - lastMainActMs) / 1000)) : silentSec;
                    const subSilentSec = lastSubActMs > 0 ? Math.max(0, Math.floor((nowMs - lastSubActMs) / 1000)) : silentSec;
                    const commandWaitSec = activeCommandSinceMs > 0 ? Math.max(0, Math.floor((nowMs - activeCommandSinceMs) / 1000)) : mainSilentSec;
                    const cancelSec = cancelingSinceMs > 0 ? Math.max(0, Math.floor((nowMs - cancelingSinceMs) / 1000)) : 0;
                    const waitingSubagentPrefix = bar.getAttribute('data-waiting-subagent-prefix') || 'Waiting for subagent';
                    const waitingCommandPrefix = bar.getAttribute('data-waiting-command-prefix') || 'Waiting for command';
                    const silentPrefix = bar.getAttribute('data-silent-prefix') || 'Silent';
                    const stallPrefix = bar.getAttribute('data-stall-prefix') || 'May be stalled';
                    const cancelLabel = bar.getAttribute('data-cancel-timeout-label') || 'Cancel timed out';

                    let mode = 'healthy';
                    let text = '';
                    let showReconnect = false;
                    if (cancelingSinceMs > 0 && cancelSec >= 15) {
                        mode = 'cancel-timeout';
                        text = cancelLabel;
                        showReconnect = true;
                    } else if (!waitingApproval) {
                        if (activeSubagents > 0) {
                            const effectiveSubSilentSec = Math.min(silentSec, subSilentSec);
                            const subagentIsProgressing = subagentHasActiveCommand || effectiveSubSilentSec < 180;
                            if (subagentIsProgressing) {
                                const waitSec = Math.max(mainSilentSec, silentSec);
                                if (waitSec >= 60) {
                                    mode = 'waiting-subagent';
                                    text = waitingSubagentPrefix + ' · ' + formatElapsedClient(waitSec);
                                } else if (activeCommands > 0 && Math.max(commandWaitSec, silentSec) >= 60) {
                                    mode = 'waiting-command';
                                    text = waitingCommandPrefix + ' · ' + formatElapsedClient(Math.max(commandWaitSec, silentSec));
                                }
                            } else if (activeCommands > 0) {
                                const waitSec = Math.max(commandWaitSec, silentSec);
                                if (waitSec >= 60) {
                                    mode = 'waiting-command';
                                    text = waitingCommandPrefix + ' · ' + formatElapsedClient(waitSec);
                                }
                            } else {
                                mode = 'stalled';
                                text = stallPrefix + ' · ' + formatElapsedClient(silentSec);
                            }
                        } else if (activeCommands > 0) {
                            const waitSec = Math.max(commandWaitSec, silentSec);
                            if (waitSec >= 60) {
                                mode = 'waiting-command';
                                text = waitingCommandPrefix + ' · ' + formatElapsedClient(waitSec);
                            }
                        } else if (silentSec >= 180) {
                            mode = 'stalled';
                            text = stallPrefix + ' · ' + formatElapsedClient(silentSec);
                        } else if (silentSec >= 60) {
                            mode = 'silent';
                            text = silentPrefix + ' ' + formatElapsedClient(silentSec);
                        }
                    }

                    livePill.classList.toggle('is-hidden', mode === 'healthy');
                    livePill.classList.toggle('is-waiting-subagent', mode === 'waiting-subagent');
                    livePill.classList.toggle('is-waiting-command', mode === 'waiting-command');
                    livePill.classList.toggle('is-silent', mode === 'silent');
                    livePill.classList.toggle('is-stalled', mode === 'stalled');
                    livePill.classList.toggle('is-cancel-timeout', mode === 'cancel-timeout');
                    if (mode !== 'healthy' && livePill.textContent !== text) {
                        livePill.textContent = text;
                    }
                    if (reconnectBtn) {
                        reconnectBtn.classList.toggle('is-hidden', !showReconnect);
                    }
                });
                return true;
            }
            function syncRunningTimerEngine() {
                if (isTimelineSuspended()) {
                    if (runningTimerInterval) {
                        clearInterval(runningTimerInterval);
                        runningTimerInterval = 0;
                    }
                    return;
                }
                const hasActive = updateRunningTimerNodes();
                if (!hasActive) {
                    if (runningTimerInterval) {
                        clearInterval(runningTimerInterval);
                        runningTimerInterval = 0;
                    }
                    return;
                }
                if (!runningTimerInterval) {
                    runningTimerInterval = setInterval(updateRunningTimerNodes, 1000);
                }
            }

            function thinkBoxKeyFor(box) {
                const wrap = box && box.closest ? box.closest('.tl-p-think[data-panel-think-id]') : null;
                return wrap ? wrap.getAttribute('data-panel-think-id') : null;
            }
            function syncThinkBoxChase(box) {
                if (!box || !box.isConnected) return;
                const key = thinkBoxKeyFor(box) || box;
                let st = thinkBoxChaseMap.get(key);
                if (!st) {
                    st = { pos: box.scrollTop || 0, target: 0, vel: 0, raf: 0, lastAt: 0, detached: false, progUntil: 0, box: box };
                    thinkBoxChaseMap.set(key, st);
                } else {
                    st.box = box;
                }
                if (st.detached) return;
                const maxTop = Math.max(0, box.scrollHeight - box.clientHeight);
                if (maxTop <= 1) {
                    st.pos = 0; st.target = 0; st.vel = 0;
                    if (st.raf) { cancelAnimationFrame(st.raf); st.raf = 0; }
                    return;
                }
                st.target = maxTop;
                if (document.hidden || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches)) {
                    if (st.raf) { cancelAnimationFrame(st.raf); st.raf = 0; }
                    st.pos = maxTop; st.vel = 0;
                    st.progUntil = Date.now() + 140;
                    box.scrollTop = maxTop;
                    return;
                }
                if (Math.abs(st.target - box.scrollTop) <= 0.6 && !st.raf) {
                    st.progUntil = Date.now() + 120;
                    box.scrollTop = st.target;
                    st.pos = st.target;
                    return;
                }
                if (st.raf) return;
                st.pos = box.scrollTop || 0;
                st.lastAt = performance.now();
                const omega = 13.0;
                const stepBox = function(now) {
                    st.raf = 0;
                    const activeBox = st.box;
                    if (!activeBox || !activeBox.isConnected || st.detached) { st.vel = 0; return; }
                    const dt = Math.min(0.032, Math.max(0.001, (now - st.lastAt) * 0.001));
                    st.lastAt = now;
                    st.target = Math.max(0, activeBox.scrollHeight - activeBox.clientHeight);
                    if (st.pos > st.target) {
                        st.pos = st.target;
                        if (st.vel > 0) st.vel = 0;
                    }
                    const diff = st.target - st.pos;
                    if ((Math.abs(diff) <= 0.6 && Math.abs(st.vel) < 12) || document.hidden) {
                        st.progUntil = Date.now() + 120;
                        activeBox.scrollTop = st.target;
                        st.pos = st.target;
                        st.vel = 0;
                        return;
                    }
                    const accel = omega * omega * diff - 2.0 * omega * st.vel;
                    st.vel += accel * dt;
                    st.pos = Math.max(0, Math.min(st.target + 2, st.pos + st.vel * dt));
                    st.progUntil = Date.now() + 140;
                    activeBox.scrollTop = st.pos;
                    st.raf = requestAnimationFrame(stepBox);
                };
                st.raf = requestAnimationFrame(stepBox);
            }

            function applyGrowBoxMetrics(box, curBoxH, st) {
                const natPadY = st.natPadTop + st.natPadBot;
                const borderY = st.borderY;
                const availForPad = Math.max(0, curBoxH - borderY);
                if (borderY > 0.05 && curBoxH < borderY) {
                    const bFrac = Math.max(0, curBoxH / borderY);
                    box.style.borderTopWidth = (st.natBorderTop * bFrac).toFixed(2) + 'px';
                    box.style.borderBottomWidth = (st.natBorderBot * bFrac).toFixed(2) + 'px';
                } else if (borderY > 0.05) {
                    if (box.style.borderTopWidth) box.style.borderTopWidth = '';
                    if (box.style.borderBottomWidth) box.style.borderBottomWidth = '';
                }
                if (natPadY > 0.05 && availForPad < natPadY) {
                    const pFrac = availForPad / natPadY;
                    box.style.paddingTop = (st.natPadTop * pFrac).toFixed(2) + 'px';
                    box.style.paddingBottom = (st.natPadBot * pFrac).toFixed(2) + 'px';
                } else if (natPadY > 0.05) {
                    if (box.style.paddingTop) box.style.paddingTop = '';
                    if (box.style.paddingBottom) box.style.paddingBottom = '';
                }
                box.style.height = curBoxH.toFixed(2) + 'px';
            }

            function clearGrowBoxStyles(st) {
                if (st.rowEl) {
                    st.rowEl.style.paddingTop = st.topSpacing + 'px';
                }
                st.box.style.transition = '';
                st.box.style.boxSizing = '';
                st.box.style.overflow = '';
                st.box.style.minHeight = '';
                st.box.style.height = '';
                st.box.style.opacity = '';
                st.box.style.paddingTop = '';
                st.box.style.paddingBottom = '';
                st.box.style.borderTopWidth = '';
                st.box.style.borderBottomWidth = '';
                if (st.sepEl) st.sepEl.style.opacity = '';
                st.box.classList.remove('animating');
            }

            function stepCollapseSprings(now) {
                collapseSpringRaf = 0;
                let anyActive = false;
                const prevDocH = document.documentElement.scrollHeight;
                const prevNatDocH = naturalDocumentHeight();
                const prevFloorAtStart = collapseFloorH;
                const viewH = window.innerHeight || 0;
                const prevScrollY = window.scrollY || 0;
                const prevMaxScroll = Math.max(0, prevDocH - viewH);
                const wasAtDocBottom = !userDetached && Math.abs(prevMaxScroll - prevScrollY) <= 2.5;
                const wasScrollAtBottom = wasAtDocBottom && prevFloorAtStart <= 0.25;
                const wasNearBottomForSprings = !userDetached && prevFloorAtStart <= 0.25 && (wasScrollAtBottom || chaseRaf !== 0 || !!window.__difIsChasingBottom || isNearBottomNow());
                const maxScrollForGrow = Math.max(0, prevNatDocH - viewH);
                const entriesToStep = [];
                activeCollapseSprings.forEach(function(st, key) {
                    if (!st.box || !st.box.isConnected) {
                        activeCollapseSprings.delete(key);
                        if (activeCollapseAnchor && activeCollapseAnchor.springKey === key) {
                            activeCollapseAnchor = null;
                        }
                        return;
                    }
                    if (st.isGrow) {
                        const rawPT = parseFloat(st.box.style.paddingTop);
                        const rawPB = parseFloat(st.box.style.paddingBottom);
                        const curPadY = (Number.isFinite(rawPT) ? rawPT : st.natPadTop)
                            + (Number.isFinite(rawPB) ? rawPB : st.natPadBot);
                        let contentSpanH = st.box.scrollHeight - curPadY;
                        if (st.box.scrollHeight <= st.box.clientHeight + 1 && st.box.firstElementChild) {
                            const firstChild = st.box.firstElementChild;
                            const lastChild = st.box.lastElementChild || firstChild;
                            const firstMT = parseFloat(getComputedStyle(firstChild).marginTop) || 0;
                            const lastMB = parseFloat(getComputedStyle(lastChild).marginBottom) || 0;
                            const span = (lastChild.getBoundingClientRect().bottom + lastMB)
                                - (firstChild.getBoundingClientRect().top - firstMT);
                            if (Number.isFinite(span) && span >= 0) {
                                contentSpanH = span;
                            }
                        }
                        const liveTargetH = (st.rowEl ? st.topSpacing : 0)
                            + (contentSpanH + st.natPadTop + st.natPadBot)
                            + st.borderY;
                        if (Math.abs(liveTargetH - st.targetH) > 1.5) {
                            st.targetH = Math.max(0, liveTargetH);
                            if (st.curH > st.targetH && st.vel > 0) st.vel = 0;
                        }
                    } else {
                        const inner = st.box.firstElementChild;
                        if (st.open && inner) {
                            st.targetH = Math.max(0, inner.scrollHeight);
                        }
                    }
                    entriesToStep.push([key, st]);
                });
                const computedSteps = [];
                let plannedShrink = 0;
                for (let i = 0; i < entriesToStep.length; i++) {
                    const key = entriesToStep[i][0];
                    const st = entriesToStep[i][1];
                    const prevAppliedH = st.curH;
                    let omega = st.omega || 8.2;
                    if (st.adaptiveGrowOmega) {
                        omega = (maxScrollForGrow > 0.5 && !userDetached) ? 13.0 : 22.0;
                    }
                    const dt = Math.min(0.032, Math.max(0.001, (now - st.lastAt) * 0.001));
                    st.lastAt = now;
                    const subSteps = dt > 0.01 ? Math.ceil(dt / 0.008) : 1;
                    const hdt = dt / subSteps;
                    for (let s = 0; s < subSteps; s++) {
                        const stepDiff = st.targetH - st.curH;
                        const accel = omega * omega * stepDiff - 2.0 * omega * st.vel;
                        st.vel += accel * hdt;
                        st.curH = Math.max(0, st.curH + st.vel * hdt);
                    }
                    const diff = st.targetH - st.curH;
                    const velThresh = 10 * (omega / 8.2);
                    const isDone = (Math.abs(diff) <= 0.5 && Math.abs(st.vel) < velThresh) || document.hidden;
                    const effectiveNextH = isDone ? st.targetH : st.curH;
                    if (prevAppliedH > effectiveNextH) {
                        plannedShrink += (prevAppliedH - effectiveNextH);
                    }
                    computedSteps.push([key, st, isDone]);
                }
                // Pre-extend collapse floor BEFORE shrinking DOM heights so WebKit never synchronously
                // clamps window.scrollY upward mid-frame before applyCollapseAnchorProgress runs.
                if (activeCollapseAnchor && prevScrollY > 0.5 && plannedShrink > 0.1) {
                    setCollapseFloorHeight(collapseFloorH + plannedShrink + 2);
                }
                let anchorSpringState = null;
                let anchorSpringFinished = false;
                for (let i = 0; i < computedSteps.length; i++) {
                    const key = computedSteps[i][0];
                    const st = computedSteps[i][1];
                    const isDone = computedSteps[i][2];
                    if (isDone) {
                        if (activeCollapseAnchor && activeCollapseAnchor.springKey === key) {
                            anchorSpringState = st;
                            anchorSpringFinished = true;
                        }
                        clearGrowBoxStyles(st);
                        activeCollapseSprings.delete(key);
                        scheduleMetrics();
                        continue;
                    }
                    if (st.isGrow) {
                        const frac = st.targetH > 0.5 ? Math.max(0, Math.min(1, st.curH / st.targetH)) : 1;
                        if (st.rowEl) {
                            const curTop = st.fixedTop ? st.topSpacing : (st.topSpacing * frac);
                            const curPanelH = Math.max(0, st.curH - curTop);
                            st.rowEl.style.paddingTop = curTop.toFixed(2) + 'px';
                            applyGrowBoxMetrics(st.box, curPanelH, st);
                        } else {
                            applyGrowBoxMetrics(st.box, st.curH, st);
                        }
                        if (st.keepOpacity) {
                            st.box.style.opacity = '1';
                        } else {
                            st.box.style.opacity = (st.curH <= 0.3 ? 0 : Math.min(1, Math.pow(frac, 0.38))).toFixed(3);
                        }
                        if (st.sepEl) {
                            st.sepEl.style.opacity = Math.min(1, frac * 2.0).toFixed(3);
                        }
                    } else {
                        st.box.style.height = st.curH.toFixed(2) + 'px';
                        if (st.keepOpacity) {
                            st.box.style.opacity = '1';
                        } else {
                            const baseFromH = (typeof st.origFromH === 'number' && st.origFromH > 0) ? st.origFromH : st.fromH;
                            const refH = Math.max(12, st.open ? st.targetH : baseFromH);
                            const frac = Math.max(0, Math.min(1, st.curH / refH));
                            st.box.style.opacity = (st.open ? Math.pow(frac, 0.55) : Math.pow(frac, 0.35)).toFixed(3);
                        }
                        if (activeCollapseAnchor && activeCollapseAnchor.springKey === key) {
                            anchorSpringState = st;
                        }
                    }
                    anyActive = true;
                }
                const newNatDocH = naturalDocumentHeight();
                const natDelta = newNatDocH - prevNatDocH;
                if (natDelta > 0.1 && collapseFloorH > 0.25) {
                    consumeCollapseFloorForGrowth(natDelta);
                }
                const consumedFloorToZero = wasAtDocBottom && prevFloorAtStart > 0.25 && collapseFloorH <= 0.25;
                let anchorJustFinishedNonManual = false;
                if (activeCollapseAnchor) {
                    if (releaseCollapseAnchorIfLiveGrowth(viewH)) {
                        anchorJustFinishedNonManual = true;
                    } else {
                        syncActiveCollapseAnchor(anchorSpringState, anchorSpringFinished);
                        if (activeCollapseAnchor && (anchorSpringFinished || !activeCollapseSprings.has(activeCollapseAnchor.springKey))) {
                            const prevWasManual = !!activeCollapseAnchor.isManual;
                            let nextKey = null;
                            let nextSt = null;
                            let bestDocY = Infinity;
                            activeCollapseSprings.forEach(function(remSt, remKey) {
                                if (!remSt || remSt.isGrow || remSt.open || !remSt.box || !remSt.box.isConnected) return;
                                const remHdr = resolveCollapseHeaderEl(remSt.box);
                                if (!remHdr || !remHdr.isConnected) return;
                                const docY = (window.scrollY || 0) + remHdr.getBoundingClientRect().top;
                                if (docY < bestDocY) {
                                    bestDocY = docY;
                                    nextKey = remKey;
                                    nextSt = remSt;
                                }
                            });
                            if (nextKey && nextSt) {
                                const remHdr = resolveCollapseHeaderEl(nextSt.box);
                                activeCollapseAnchor = null;
                                planCollapseAnchorForBox(nextSt.box, remHdr, nextKey, nextSt.curH, nextSt.targetH, prevWasManual, remHdr.getBoundingClientRect().top);
                            } else {
                                anchorJustFinishedNonManual = !prevWasManual;
                                activeCollapseAnchor = null;
                            }
                        }
                    }
                }
                if (!activeCollapseAnchor) {
                    const natMaxScrollNow = Math.max(0, naturalDocumentHeight() - viewH);
                    const curScrollAfter = window.scrollY || 0;
                    if (!userDetached && (natMaxScrollNow > curScrollAfter + 0.5) && (wasNearBottomForSprings || anchorJustFinishedNonManual || consumedFloorToZero)) {
                        if (collapseFloorH > 0.25) {
                            setCollapseFloorHeight(0);
                        }
                        const targetBottom = effectiveBottomChaseTarget(viewH, curScrollAfter);
                        if (!window.__difIsScrollingToBottom && targetBottom > curScrollAfter + 0.1) {
                            const stepDist = targetBottom - curScrollAfter;
                            const syncMaxStep = Math.max(40, Math.max(0, natDelta) + 4);
                            const canLockSync = ((wasScrollAtBottom || consumedFloorToZero) && stepDist <= syncMaxStep)
                                || (anchorJustFinishedNonManual && stepDist <= 14);
                            if (canLockSync) {
                                lastScrollTop = targetBottom;
                                chasePos = targetBottom;
                                chaseTarget = targetBottom;
                                chaseVel = 0;
                                programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 160);
                                window.scrollTo({ top: targetBottom, behavior: 'auto' });
                            } else if (!chaseRaf) {
                                startBottomChase();
                            }
                        }
                    } else {
                        const newDocH = document.documentElement.scrollHeight;
                        const deltaDocH = newDocH - prevDocH;
                        const newMaxScroll = Math.max(0, newDocH - viewH);
                        if (!userDetached && wasNearBottomForSprings) {
                            if (deltaDocH > 0.1 && !window.__difIsScrollingToBottom) {
                                if (wasScrollAtBottom) {
                                    lastScrollTop = newMaxScroll;
                                    chasePos = newMaxScroll;
                                    chaseTarget = newMaxScroll;
                                    chaseVel = 0;
                                    programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 160);
                                    window.scrollTo({ top: newMaxScroll, behavior: 'auto' });
                                } else if (!chaseRaf) {
                                    startBottomChase();
                                }
                            } else if (deltaDocH < -0.1) {
                                programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 160);
                                if (prevScrollY > newMaxScroll) {
                                    lastScrollTop = newMaxScroll;
                                    chasePos = newMaxScroll;
                                    chaseTarget = newMaxScroll;
                                }
                            }
                        }
                    }
                }
                syncRunningBarPinOnly();
                syncContentClipForPinnedBar();
                if (anyActive) {
                    collapseSpringRaf = requestAnimationFrame(stepCollapseSprings);
                }
            }

            function animateGrowElement(box, growKey, opts) {
                if (!box) return;
                const rowEl = (opts && opts.rowEl) || null;
                const topSpacing = (opts && typeof opts.topSpacing === 'number') ? opts.topSpacing : 0;
                const sepEl = (opts && opts.sepEl) || null;
                const keepOpacity = !!(opts && opts.keepOpacity);
                const fixedTop = !!(opts && opts.fixedTop);
                const existing = growKey ? activeCollapseSprings.get(growKey) : null;
                const fromH = (opts && typeof opts.fromH === 'number') ? opts.fromH : (existing ? existing.curH : 0);
                const startVel = (opts && typeof opts.startVel === 'number') ? opts.startVel : (existing ? existing.vel : 0);
                box.style.height = '';
                box.style.minHeight = '';
                box.style.paddingTop = '';
                box.style.paddingBottom = '';
                box.style.borderTopWidth = '';
                box.style.borderBottomWidth = '';
                const cs = getComputedStyle(box);
                const natPadTop = parseFloat(cs.paddingTop) || 0;
                const natPadBot = parseFloat(cs.paddingBottom) || 0;
                const natBorderTop = parseFloat(cs.borderTopWidth) || 0;
                const natBorderBot = parseFloat(cs.borderBottomWidth) || 0;
                const borderY = natBorderTop + natBorderBot;
                const naturalBoxH = box.getBoundingClientRect().height;
                const targetH = (rowEl ? topSpacing : 0) + naturalBoxH;
                if (document.hidden || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) || targetH < 1 || Math.abs(targetH - fromH) < 0.5) {
                    if (growKey) activeCollapseSprings.delete(growKey);
                    clearGrowBoxStyles({ box: box, rowEl: rowEl, topSpacing: topSpacing, sepEl: sepEl });
                    scheduleMetrics();
                    return;
                }
                const initFrac = targetH > 0.5 ? Math.max(0, Math.min(1, fromH / targetH)) : 0;
                const keepGrowLastAt = (existing && existing.isGrow && typeof existing.lastAt === 'number')
                    ? existing.lastAt
                    : performance.now();
                const springMeta = {
                    box: box,
                    rowEl: rowEl,
                    topSpacing: topSpacing,
                    fixedTop: fixedTop,
                    sepEl: sepEl,
                    natPadTop: natPadTop,
                    natPadBot: natPadBot,
                    natBorderTop: natBorderTop,
                    natBorderBot: natBorderBot,
                    borderY: borderY,
                    curH: fromH,
                    fromH: fromH,
                    targetH: targetH,
                    vel: startVel,
                    open: true,
                    isGrow: true,
                    adaptiveGrowOmega: true,
                    keepOpacity: keepOpacity,
                    lastAt: keepGrowLastAt
                };
                box.classList.add('animating');
                box.style.transition = 'none';
                box.style.boxSizing = 'border-box';
                box.style.overflow = 'hidden';
                box.style.minHeight = '0px';
                if (rowEl) {
                    const initTop = fixedTop ? topSpacing : (topSpacing * initFrac);
                    rowEl.style.paddingTop = initTop.toFixed(2) + 'px';
                    applyGrowBoxMetrics(box, Math.max(0, fromH - initTop), springMeta);
                } else {
                    applyGrowBoxMetrics(box, fromH, springMeta);
                }
                box.style.opacity = keepOpacity ? '1' : (fromH <= 0.3 ? 0 : Math.min(1, Math.pow(initFrac, 0.38))).toFixed(3);
                if (sepEl) sepEl.style.opacity = Math.min(1, initFrac * 2.0).toFixed(3);
                const maxScrollNow = Math.max(0, naturalDocumentHeight() - (window.innerHeight || 0));
                springMeta.omega = (maxScrollNow > 0.5 && !userDetached) ? 13.0 : 22.0;
                activeCollapseSprings.set(growKey, springMeta);
                if (!collapseSpringRaf) {
                    collapseSpringRaf = requestAnimationFrame(stepCollapseSprings);
                }
            }

            function animateCollapseBox(box, shouldOpen, knownFromHeight, collapseKey, isManual, keepOpacity, anchorOpts) {
                if (!box) return;
                const inner = box.firstElementChild;
                if (!inner) return;
                const existing = collapseKey ? activeCollapseSprings.get(collapseKey) : null;
                const sameDirExisting = !!(existing && !existing.isGrow && existing.open === shouldOpen);
                const effectiveManual = !!(isManual || (sameDirExisting && existing.isManual));
                const fromH = (typeof knownFromHeight === 'number')
                    ? knownFromHeight
                    : (existing ? existing.curH : box.getBoundingClientRect().height);
                const baseOrigFromH = (sameDirExisting && typeof existing.origFromH === 'number')
                    ? Math.max(existing.origFromH, fromH)
                    : fromH;
                const origFromH = baseOrigFromH;
                const startVel = sameDirExisting ? existing.vel : 0;
                // Lock pre-collapse visual height and .animating BEFORE any layout read so toggling off .open
                // never momentarily collapses scrollHeight and causes WebKit to clamp window.scrollY downward.
                box.classList.add('animating');
                box.style.transition = 'none';
                box.style.height = fromH.toFixed(2) + 'px';
                const targetH = shouldOpen ? Math.max(0, inner.scrollHeight) : 0;
                const key = collapseKey || ('anon-' + performance.now() + '-' + Math.random());
                const anchorHeaderEl = (anchorOpts && anchorOpts.headerEl) || null;
                const overrideHdrTop = (anchorOpts && typeof anchorOpts.beforeHeaderTop === 'number') ? anchorOpts.beforeHeaderTop : undefined;
                const preserveAnchor = !!(anchorOpts && anchorOpts.preserveExistingAnchor);
                if (!shouldOpen && fromH > targetH + 0.5) {
                    planCollapseAnchorForBox(box, anchorHeaderEl, key, origFromH, targetH, effectiveManual, overrideHdrTop, preserveAnchor);
                } else if (shouldOpen && activeCollapseAnchor && activeCollapseAnchor.springKey === key) {
                    activeCollapseAnchor = null;
                }
                if (document.hidden || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) || Math.abs(targetH - fromH) < 1) {
                    if (collapseKey) activeCollapseSprings.delete(collapseKey);
                    box.style.transition = '';
                    box.style.height = '';
                    box.style.opacity = '';
                    box.classList.remove('animating');
                    if (activeCollapseAnchor && activeCollapseAnchor.springKey === key && !deferCollapseAnchorApply) {
                        applyCollapseAnchorProgress(1);
                        activeCollapseAnchor = null;
                    }
                    scheduleMetrics();
                    return;
                }
                if (keepOpacity) {
                    box.style.opacity = '1';
                } else {
                    const refH = Math.max(12, shouldOpen ? targetH : origFromH);
                    const frac = Math.max(0, Math.min(1, fromH / refH));
                    box.style.opacity = (shouldOpen ? Math.pow(frac, 0.55) : Math.pow(frac, 0.35)).toFixed(3);
                }
                if (activeCollapseAnchor && activeCollapseAnchor.springKey === key && !preserveAnchor && !deferCollapseAnchorApply) {
                    applyCollapseAnchorProgress(0);
                }
                const isSendAuto = !!(anchorOpts && anchorOpts.isSendAutoCollapse);
                const isToolAuto = (typeof key === 'string') && (key.indexOf('ptool:') === 0 || key.indexOf('tool:') === 0 || key.indexOf('pout:') === 0);
                const maxScrollForCollapse = Math.max(0, naturalDocumentHeight() - (window.innerHeight || 0));
                const toolMatchedOmega = (maxScrollForCollapse > 0.5 && !userDetached) ? 13.0 : 22.0;
                const omega = effectiveManual
                    ? 16.4
                    : ((sameDirExisting && typeof existing.omega === 'number')
                        ? existing.omega
                        : (isSendAuto ? 13.0 : ((shouldOpen || isToolAuto) ? toolMatchedOmega : 5.8)));
                const keepLastAt = (sameDirExisting && typeof existing.lastAt === 'number')
                    ? existing.lastAt
                    : performance.now();
                activeCollapseSprings.set(key, {
                    box: box,
                    curH: fromH,
                    fromH: fromH,
                    origFromH: origFromH,
                    targetH: targetH,
                    vel: startVel,
                    open: shouldOpen,
                    isManual: effectiveManual,
                    omega: omega,
                    keepOpacity: !!keepOpacity,
                    lastAt: keepLastAt
                });
                if (!collapseSpringRaf) {
                    collapseSpringRaf = requestAnimationFrame(stepCollapseSprings);
                }
            }

            function syncThinkRevealNode(b, snapExisting) {
                if (!b) return false;
                const instant = document.hidden || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
                const key = b.getAttribute('data-think-key');
                const raw = b.getAttribute('data-raw-text') || '';
                const total = raw.length;
                let shown = thinkRevealProgress.get(key);
                if (instant) {
                    shown = total;
                    thinkRevealProgress.set(key, shown);
                } else if (shown === undefined) {
                    shown = snapExisting
                        ? (total > 96 ? Math.max(0, total - 56) : Math.min(total, 3))
                        : Math.min(total, 3);
                    thinkRevealProgress.set(key, shown);
                }
                if (shown > total) {
                    shown = total;
                    thinkRevealProgress.set(key, shown);
                }
                const vis = b.querySelector('.tl-think-visible');
                if (vis) {
                    const nextText = raw.slice(0, shown);
                    if (vis.textContent !== nextText) vis.textContent = nextText;
                }
                return shown < total;
            }

            function stepThinkReveal() {
                thinkRevealRaf = 0;
                if (window.__difIsProgrammaticScrolling) return;
                const bodies = document.querySelectorAll('.tl-think-body[data-streaming="1"][data-think-key]');
                if (!bodies.length) return;
                const wasNearBottom = !userDetached && (chaseRaf !== 0 || !!window.__difIsChasingBottom || isNearBottomNow());
                const prevDocH = document.documentElement.scrollHeight;
                const prevNatDocH = naturalDocumentHeight();
                let hasPending = false;
                let revealedAny = false;
                bodies.forEach(function(b) {
                    const key = b.getAttribute('data-think-key');
                    const raw = b.getAttribute('data-raw-text') || '';
                    const total = raw.length;
                    let shown = thinkRevealProgress.get(key);
                    if (shown === undefined) {
                        shown = Math.min(total, 3);
                    }
                    if (shown > total) shown = total;
                    if (shown < total) {
                        const rem = total - shown;
                        const step = document.hidden ? rem : Math.max(1, Math.min(rem, 24, Math.ceil(rem / 14)));
                        shown = Math.min(total, shown + step);
                        thinkRevealProgress.set(key, shown);
                        const vis = b.querySelector('.tl-think-visible');
                        const nextText = raw.slice(0, shown);
                        if (vis && vis.textContent !== nextText) {
                            vis.textContent = nextText;
                            revealedAny = true;
                        }
                        if (shown < total) hasPending = true;
                    } else {
                        const vis = b.querySelector('.tl-think-visible');
                        if (vis && vis.textContent !== raw) {
                            vis.textContent = raw;
                            revealedAny = true;
                        }
                    }
                    const tb = b.closest('.tl-p-think.open .tl-p-think-box.live');
                    if (tb) syncThinkBoxChase(tb);
                });
                if (revealedAny) {
                    const newNatDocH = naturalDocumentHeight();
                    if (newNatDocH > prevNatDocH && collapseFloorH > 0.25) {
                        consumeCollapseFloorForGrowth(newNatDocH - prevNatDocH);
                    }
                    const viewHReveal = window.innerHeight || 0;
                    const curYReveal = window.scrollY || 0;
                    const remShrinkReveal = remainingActiveCollapseShrink();
                    const natOverflowReveal = (newNatDocH - remShrinkReveal) - (curYReveal + viewHReveal);
                    syncRunningBarPinOnly();
                    if (natOverflowReveal > 1.5 && wasNearBottom && (!activeCollapseAnchor || !activeCollapseAnchor.isManual)) {
                        activeCollapseAnchor = null;
                        setCollapseFloorHeight(0);
                        startBottomChase();
                    } else if (document.documentElement.scrollHeight !== prevDocH) {
                        if (wasNearBottom && collapseFloorH <= 0.25 && document.documentElement.scrollHeight > prevDocH) {
                            startBottomChase();
                        }
                    }
                    syncContentClipForPinnedBar();
                }
                if (hasPending) {
                    thinkRevealRaf = requestAnimationFrame(stepThinkReveal);
                }
            }

            function syncThinkRevealEngine(snapExisting) {
                const bodies = document.querySelectorAll('.tl-think-body[data-streaming="1"][data-think-key]');
                let needsTick = false;
                bodies.forEach(function(b) {
                    if (syncThinkRevealNode(b, !!snapExisting)) needsTick = true;
                    const tb = b.closest('.tl-p-think.open .tl-p-think-box.live');
                    if (tb) syncThinkBoxChase(tb);
                });
                if (needsTick && !thinkRevealRaf) {
                    thinkRevealRaf = requestAnimationFrame(stepThinkReveal);
                }
            }

            function stopBottomChase() {
                if (chaseRaf) {
                    cancelAnimationFrame(chaseRaf);
                    chaseRaf = 0;
                }
                chaseVel = 0;
                chaseLastAt = 0;
                chaseTargetDirty = false;
                const wasChasing = !!window.__difIsChasingBottom;
                window.__difIsChasingBottom = false;
                if (wasChasing) {
                    syncOrbEngine();
                }
            }

            function startBottomChase() {
                userDetached = false;
                chaseTargetDirty = true;
                const viewHInit = window.innerHeight || 0;
                const curYInit = window.scrollY || 0;
                chaseTarget = effectiveBottomChaseTarget(viewHInit, curYInit);
                if (document.hidden) {
                    stopBottomChase();
                    lastScrollTop = chaseTarget;
                    chasePos = chaseTarget;
                    programmaticScrollUntil = Date.now() + 140;
                    window.scrollTo({ top: chaseTarget, behavior: 'auto' });
                    scheduleMetrics();
                    return;
                }
                if (chaseRaf) return;
                chasePos = curYInit;
                if (Math.abs(chaseTarget - chasePos) <= 0.6 && activeCollapseSprings.size === 0 && spacerAnimState.raf === 0) {
                    if (Math.abs(chaseTarget - chasePos) > 0.1) {
                        lastScrollTop = chaseTarget;
                        programmaticScrollUntil = Date.now() + 140;
                        window.scrollTo({ top: chaseTarget, behavior: 'auto' });
                    }
                    window.__difIsChasingBottom = false;
                    scheduleMetrics();
                    return;
                }
                if (window.__difPausePrewarm) window.__difPausePrewarm(false);
                window.__difIsChasingBottom = true;
                if (lastNearReported !== true) {
                    lastNearReported = true;
                    post({
                        type: 'scrollMetrics',
                        scrollTop: chasePos,
                        scrollHeight: document.documentElement.scrollHeight || 0,
                        clientHeight: window.innerHeight || 0,
                        isNearBottom: true,
                        userDetached: false,
                        activeTurnID: null
                    });
                }
                chaseLastAt = performance.now();
                const omega = 13.0;
                const stepChase = function(now) {
                    chaseRaf = 0;
                    if (userDetached || window.__difIsProgrammaticScrolling) {
                        chaseVel = 0;
                        window.__difIsChasingBottom = false;
                        scheduleMetrics();
                        syncThinkRevealEngine();
                        syncOrbEngine();
                        return;
                    }
                    const dt = Math.min(0.032, Math.max(0.001, (now - chaseLastAt) * 0.001));
                    chaseLastAt = now;
                    if (chaseTargetDirty || activeCollapseSprings.size > 0 || spacerAnimState.raf !== 0) {
                        const viewHChase = window.innerHeight || 0;
                        chaseTarget = effectiveBottomChaseTarget(viewHChase, chasePos);
                        chaseTargetDirty = false;
                    }
                    const target = chaseTarget;
                    if (chasePos > target) {
                        chasePos = target;
                        if (chaseVel > 0) chaseVel = 0;
                    }
                    const diff = target - chasePos;
                    if ((Math.abs(diff) <= 0.6 && Math.abs(chaseVel) < 12 && activeCollapseSprings.size === 0 && spacerAnimState.raf === 0) || document.hidden) {
                        const liveCur = window.scrollY || 0;
                        if (Math.abs(target - liveCur) > 0.25) {
                            lastScrollTop = target;
                            programmaticScrollUntil = Date.now() + 140;
                            window.scrollTo({ top: target, behavior: 'auto' });
                        }
                        chasePos = target;
                        chaseVel = 0;
                        window.__difIsChasingBottom = false;
                        scheduleMetrics();
                        syncThinkRevealEngine();
                        syncOrbEngine();
                        syncRunningBarPinOnly();
                        syncContentClipForPinnedBar();
                        if (window.__difSchedulePrewarm) window.__difSchedulePrewarm('.tl-row');
                        return;
                    }
                    if (activeCollapseSprings.size > 0 && Math.abs(diff) <= 0.25 && Math.abs(chaseVel) < 1) {
                        window.__difIsChasingBottom = true;
                        chaseRaf = requestAnimationFrame(stepChase);
                        return;
                    }
                    const accel = omega * omega * diff - 2.0 * omega * chaseVel;
                    chaseVel += accel * dt;
                    chasePos = Math.max(0, Math.min(target, chasePos + chaseVel * dt));
                    lastScrollTop = chasePos;
                    programmaticScrollUntil = Date.now() + 160;
                    window.__difIsChasingBottom = true;
                    window.scrollTo({ top: chasePos, behavior: 'auto' });
                    syncContentClipForPinnedBar();
                    chaseRaf = requestAnimationFrame(stepChase);
                };
                chaseRaf = requestAnimationFrame(stepChase);
            }

            function isNearBottomNow() {
                const docH = naturalDocumentHeight();
                const viewH = window.innerHeight || 1;
                const top = window.scrollY || 0;
                return (docH - (top + viewH)) <= 48;
            }

            function isAtStrictBottomNow() {
                const docH = naturalDocumentHeight();
                const viewH = window.innerHeight || 1;
                const top = window.scrollY || 0;
                return (docH - (top + viewH)) <= 4;
            }

            function findActiveTurnID() {
                const viewH = window.innerHeight || 1;
                const targetY = Math.min(115, viewH * 0.28);
                const elems = col.children;
                const len = elems.length;
                if (!len) return null;
                function resolveSegmentMarkerID(rowIdx, turnID) {
                    for (let j = rowIdx; j >= 0; j--) {
                        const rowEl = elems[j];
                        if (!rowEl) continue;
                        if (rowEl.getAttribute('data-turn-id') !== turnID) break;
                        const suid = rowEl.getAttribute('data-scroll-uuid');
                        if (suid) return suid;
                    }
                    return turnID;
                }
                let lo = 0, hi = len - 1, anchorIdx = 0;
                while (lo <= hi) {
                    const mid = (lo + hi) >> 1;
                    const r = elems[mid].getBoundingClientRect();
                    if (r.bottom <= 0) {
                        lo = mid + 1;
                    } else if (r.top >= viewH) {
                        hi = mid - 1;
                    } else {
                        anchorIdx = mid;
                        break;
                    }
                    anchorIdx = mid;
                }
                let start = Math.max(0, anchorIdx - 6);
                let end = Math.min(len - 1, anchorIdx + 6);
                let bestID = null;
                let bestIdx = -1;
                let bestDist = Infinity;
                for (let i = start; i <= end; i++) {
                    const el = elems[i];
                    const tid = el.getAttribute('data-turn-id');
                    if (!tid) continue;
                    const r = el.getBoundingClientRect();
                    if (r.bottom <= 0 || r.top >= viewH) continue;
                    if (r.top <= targetY && r.bottom >= targetY) return resolveSegmentMarkerID(i, tid);
                    const d = r.top > targetY ? (r.top - targetY) : (targetY - r.bottom);
                    if (d < bestDist) { bestDist = d; bestID = tid; bestIdx = i; }
                }
                return bestIdx >= 0 ? resolveSegmentMarkerID(bestIdx, bestID) : null;
            }

            function reportMetrics() {
                metricsRaf = 0;
                if (window.__difIsProgrammaticScrolling || window.__difIsChasingBottom) {
                    return;
                }
                const now = Date.now();
                const nearNow = isNearBottomNow();
                const strictBottomNow = isAtStrictBottomNow();
                const isUserScroll = (now - lastUserInputScrollAt) < 420 && (now - lastResizeAt) > 220;
                if (userDetached && strictBottomNow && collapseFloorH <= 0.25 && now > programmaticScrollUntil) {
                    userDetached = false;
                }
                const scrollingToBottom = !userDetached && now < programmaticScrollUntil;
                const near = (!userDetached && nearNow) || scrollingToBottom;
                if (lastNearReported === near && (now - lastUserMetricsAt) < 55) {
                    return;
                }
                lastProgMetricsAt = now;
                lastUserMetricsAt = now;
                lastNearReported = near;
                post({
                    type: 'scrollMetrics',
                    scrollTop: window.scrollY || 0,
                    scrollHeight: document.documentElement.scrollHeight || 0,
                    clientHeight: window.innerHeight || 0,
                    isNearBottom: near,
                    userDetached: userDetached,
                    isUserScroll: isUserScroll,
                    activeTurnID: findActiveTurnID()
                });
            }

            function scheduleMetrics() {
                if (!metricsRaf) metricsRaf = requestAnimationFrame(reportMetrics);
            }
            window.__difOnProgrammaticScrollStart = function() {
                post({ type: 'programmaticScroll', active: true });
            };
            window.__difOnSmoothScrollStep = function() {
                syncContentClipForPinnedBar();
            };
            window.__difOnSmoothScrollSettled = function() {
                window.__difIsScrollingToBottom = false;
                lastProgMetricsAt = 0;
                post({ type: 'programmaticScroll', active: false });
                scheduleMetrics();
                syncThinkRevealEngine();
                syncOrbEngine();
                syncRunningBarPinOnly();
                syncContentClipForPinnedBar();
                if (window.__difSchedulePrewarm) window.__difSchedulePrewarm('.tl-row');
            };

            document.addEventListener('wheel', function(e){
                if (e.deltaY < -0.5 && e.target && e.target.closest) {
                    const tb = e.target.closest('.tl-p-think-box');
                    if (tb) {
                        const key = thinkBoxKeyFor(tb) || tb;
                        let st = thinkBoxChaseMap.get(key);
                        if (!st) {
                            st = { pos: tb.scrollTop || 0, target: 0, vel: 0, raf: 0, lastAt: 0, detached: true, progUntil: 0, box: tb };
                            thinkBoxChaseMap.set(key, st);
                        } else {
                            st.box = tb;
                            st.detached = true;
                            if (st.raf) { cancelAnimationFrame(st.raf); st.raf = 0; }
                        }
                    }
                }
            }, { passive: true, capture: true });

            document.addEventListener('scroll', function(e){
                const tb = e.target;
                if (!tb || !tb.classList || !tb.classList.contains('tl-p-think-box')) return;
                const key = thinkBoxKeyFor(tb) || tb;
                let st = thinkBoxChaseMap.get(key);
                if (!st) {
                    st = { pos: tb.scrollTop || 0, target: 0, vel: 0, raf: 0, lastAt: 0, detached: false, progUntil: 0, box: tb };
                    thinkBoxChaseMap.set(key, st);
                } else {
                    st.box = tb;
                }
                if (Date.now() <= st.progUntil) return;
                const distToBottom = (tb.scrollHeight - tb.clientHeight) - tb.scrollTop;
                if (distToBottom <= 12) {
                    st.detached = false;
                } else {
                    st.detached = true;
                    if (st.raf) { cancelAnimationFrame(st.raf); st.raf = 0; }
                }
            }, { passive: true, capture: true });

            window.addEventListener('wheel', function(e){
                lastUserInputScrollAt = Date.now();
                const tb = e.target && e.target.closest ? e.target.closest('.tl-p-think-box, .tl-p-well-box, .tl-tool-well') : null;
                const innerCanScroll = tb && (
                    (e.deltaY < -0.05 && tb.scrollTop > 0.5)
                    || (e.deltaY > 0.05 && (tb.scrollHeight - tb.clientHeight - tb.scrollTop) > 0.5)
                );
                if (innerCanScroll) return;
                if (e.deltaY < -0.05) {
                    detachFromBottomForUser(false);
                } else if (e.deltaY > 0.05) {
                    clearCollapseAnchorForUserScroll();
                }
            }, { passive: true });

            window.addEventListener('scroll', function(){
                const cur = window.scrollY || 0;
                const now = Date.now();
                const recentUserInput = (now - lastUserInputScrollAt) < 420 && (now - lastResizeAt) > 220;
                if (recentUserInput && now > programmaticScrollUntil && !window.__difIsScrollingToBottom && !window.__difIsChasingBottom && !window.__difIsProgrammaticScrolling && cur + 2 < lastScrollTop) {
                    detachFromBottomForUser(false);
                } else if (!userDetached) {
                    syncRunningBarPinOnly();
                }
                if (!activeCollapseAnchor && collapseFloorH > 0.25 && !window.__difIsScrollingToBottom) {
                    reclaimExcessCollapseFloor();
                }
                if (Math.abs(cur - lastScrollTop) > 1 && lastPostedContextTurnID !== null) {
                    postContextTurn(null, null);
                }
                lastScrollTop = cur;
                scheduleMetrics();
            }, { passive: true });

            function applyResponsiveColumnGeometry() {
                if (!geometryLayoutConfig) return;
                const vpW = window.innerWidth || 0;
                if (vpW <= 1) return;
                const maxW = geometryLayoutConfig.modeMaxContentWidth || 0;
                const colW = maxW > 0 ? Math.min(vpW, maxW) : vpW;
                let leading = geometryLayoutConfig.baseLeadingInset;
                let trailing = geometryLayoutConfig.baseTrailingInset;
                if (geometryLayoutConfig.fixedHorizontalPadding >= 0) {
                    leading = geometryLayoutConfig.fixedHorizontalPadding;
                    trailing = geometryLayoutConfig.fixedHorizontalPadding;
                } else if (colW > 1 && colW < 860) {
                    const ratio = Math.max(0, Math.min(1, (colW - 420.0) / 440.0));
                    leading = Math.min(leading, Math.round(14.0 + Math.max(0.0, leading - 14.0) * ratio));
                    trailing = Math.min(trailing, Math.round(14.0 + Math.max(0.0, trailing - 14.0) * ratio));
                }
                const originX = (maxW > 0 ? Math.max(0, (vpW - colW) * 0.5) : 0) + leading;
                const contentW = Math.max(120, Math.round(Math.max(120, colW - leading - trailing) * 2) / 2);
                col.style.marginLeft = originX + 'px';
                col.style.width = contentW + 'px';
            }

            window.addEventListener('resize', function(){
                lastResizeAt = Date.now();
                const wasNear = !userDetached && isNearBottomNow();
                applyResponsiveColumnGeometry();
                if (wasNear && !userDetached) {
                    const maxTop = Math.max(0, document.documentElement.scrollHeight - (window.innerHeight || 0));
                    programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 180);
                    lastScrollTop = maxTop;
                    window.scrollTo({ top: maxTop, behavior: 'auto' });
                }
                syncRunningBarPinOnly();
                scheduleMetrics();
            });

            function settleSpacerForSendTarget() {
                if (!spacerAnimState.raf || !spacer || !spacer.isConnected) return;
                stopSpacerAnim();
                const finalH = spacerAnimState.targetH;
                spacerAnimState.fromH = finalH;
                spacerAnimState.curH = finalH;
                spacer.style.height = finalH + 'px';
            }

            function scrollToBottomImpl(animated, opts) {
                stopBottomChase();
                const fromSend = !!(opts && opts.fromSend);
                const viewHNow = window.innerHeight || 0;
                const curTopNow = window.scrollY || 0;
                const remainingShrinkNow = remainingActiveCollapseShrink();
                const postCollapseMaxScroll = Math.max(0, naturalDocumentHeight() - remainingShrinkNow - viewHNow);
                const preserveCollapseAnchor = fromSend && (
                    (activeCollapseAnchor && postCollapseMaxScroll <= curTopNow + 1.5)
                    || (collapseFloorH > 0.25 && postCollapseMaxScroll <= curTopNow + 1.5)
                );
                userDetached = false;
                if (preserveCollapseAnchor) {
                    window.__difIsScrollingToBottom = false;
                    if (activeCollapseAnchor) {
                        syncActiveCollapseAnchor();
                    }
                    syncRunningBarPinOnly();
                    syncContentClipForPinnedBar();
                    scheduleMetrics();
                    if (opts && opts.onDone) opts.onDone();
                    return 0;
                }
                activeCollapseAnchor = null;
                setCollapseFloorHeight(0);
                if (fromSend) {
                    settleSpacerForSendTarget();
                }
                const anim = !!animated;
                const maxTopNow = Math.max(0, document.documentElement.scrollHeight - viewHNow);
                const targetDest = (remainingShrinkNow > 0.5 && fromSend) ? postCollapseMaxScroll : maxTopNow;
                const trackBottom = !(remainingShrinkNow > 0.5 && fromSend);
                const alreadyAtBottom = Math.abs(targetDest - curTopNow) <= 2.5;
                let durOverride = (opts && typeof opts.durationMs === 'number' && opts.durationMs > 0) ? opts.durationMs : 0;
                if (durOverride <= 0 && opts && opts.useQuickSendDuration && !alreadyAtBottom) {
                    const sendDist = Math.max(0, targetDest - curTopNow);
                    durOverride = Math.min(280, Math.max(200, Math.round(180 + sendDist * 0.28)));
                }
                const maxDurOverride = (opts && typeof opts.maxDurationMs === 'number' && opts.maxDurationMs > 0)
                    ? opts.maxDurationMs
                    : (fromSend ? 460 : 0);
                programmaticScrollUntil = Date.now() + (anim ? Math.max(240, durOverride || maxDurOverride || 980) : 120);
                window.__difIsScrollingToBottom = true;
                let scheduledDurMs = 0;
                if (window.__difSmoothScrollTo && !alreadyAtBottom) {
                    scheduledDurMs = anim ? (durOverride || maxDurOverride || 460) : 0;
                    const scrollOpts = {
                        isBottom: trackBottom,
                        onDone: function() {
                            window.__difIsScrollingToBottom = false;
                            lastScrollTop = window.scrollY || 0;
                            programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 80);
                            scheduleMetrics();
                            if (opts && opts.onDone) opts.onDone();
                            if (!userDetached && !trackBottom) {
                                const remBottom = Math.max(0, naturalDocumentHeight() - remainingActiveCollapseShrink() - (window.innerHeight || 0));
                                if (remBottom > (window.scrollY || 0) + 1.5) {
                                    startBottomChase();
                                }
                            }
                        }
                    };
                    if (opts && opts.easing) {
                        scrollOpts.easing = opts.easing;
                    }
                    if (opts && opts.onProgress) {
                        scrollOpts.onProgress = opts.onProgress;
                    }
                    if (opts && opts.onCancel) {
                        scrollOpts.onCancel = opts.onCancel;
                    }
                    if (durOverride > 0) {
                        scrollOpts.durationMs = durOverride;
                    } else if (maxDurOverride > 0) {
                        scrollOpts.maxDurationMs = maxDurOverride;
                    }
                    window.__difSmoothScrollTo(trackBottom ? 0 : targetDest, anim, scrollOpts);
                } else {
                    if (!alreadyAtBottom) {
                        lastScrollTop = targetDest;
                        window.scrollTo({ top: targetDest, behavior: anim ? 'smooth' : 'auto' });
                    }
                    window.__difIsScrollingToBottom = false;
                    if (opts && opts.onDone) opts.onDone();
                }
                syncRunningBarPinOnly();
                syncContentClipForPinnedBar();
                scheduleMetrics();
                return scheduledDurMs;
            }

            function clearJumpCitationHighlight() {
                clearTimeout(jumpCiteHoldTimer);
                clearTimeout(jumpCiteClearTimer);
                jumpCiteHoldTimer = 0;
                jumpCiteClearTimer = 0;
                activeJumpCiteRange = null;
                if (jumpCiteHlLayer) {
                    jumpCiteHlLayer.classList.remove('fading');
                    jumpCiteHlLayer.innerHTML = '';
                }
            }

            function mergeHighlightLineRects(rects) {
                if (!rects || rects.length <= 1) return rects || [];
                const sorted = rects.slice().sort(function(a, b) {
                    if (Math.abs(a.top - b.top) > 4) return a.top - b.top;
                    return a.left - b.left;
                });
                const merged = [];
                for (let i = 0; i < sorted.length; i++) {
                    const r = sorted[i];
                    const cur = merged.length ? merged[merged.length - 1] : null;
                    if (cur
                        && Math.abs(r.top - cur.top) <= 4
                        && Math.abs((r.top + r.height) - (cur.top + cur.height)) <= 5
                        && r.left <= (cur.left + cur.width + 6)) {
                        const right = Math.max(cur.left + cur.width, r.left + r.width);
                        const bottom = Math.max(cur.top + cur.height, r.top + r.height);
                        cur.left = Math.min(cur.left, r.left);
                        cur.top = Math.min(cur.top, r.top);
                        cur.width = right - cur.left;
                        cur.height = bottom - cur.top;
                    } else {
                        merged.push({ left: r.left, top: r.top, width: r.width, height: r.height });
                    }
                }
                return merged;
            }

            function renderJumpCitationHighlightRects() {
                if (!jumpCiteHlLayer || !activeJumpCiteRange) return;
                const common = activeJumpCiteRange.commonAncestorContainer;
                if (!common || !common.isConnected) return;
                const rects = mergeHighlightLineRects(snapshotRangeRects(activeJumpCiteRange));
                jumpCiteHlLayer.innerHTML = '';
                if (!rects.length) return;
                const frag = document.createDocumentFragment();
                for (let i = 0; i < rects.length; i++) {
                    const r = rects[i];
                    const d = document.createElement('div');
                    d.className = 'dif-jump-cite-hl-rect';
                    d.style.left = (r.left - 2).toFixed(1) + 'px';
                    d.style.top = (r.top - 0.5).toFixed(1) + 'px';
                    d.style.width = (r.width + 4).toFixed(1) + 'px';
                    d.style.height = (r.height + 1).toFixed(1) + 'px';
                    frag.appendChild(d);
                }
                jumpCiteHlLayer.appendChild(frag);
            }

            function scheduleJumpCitationFade(holdMs) {
                clearTimeout(jumpCiteHoldTimer);
                clearTimeout(jumpCiteClearTimer);
                jumpCiteHoldTimer = setTimeout(function() {
                    if (jumpCiteHlLayer) jumpCiteHlLayer.classList.add('fading');
                    jumpCiteClearTimer = setTimeout(function() {
                        clearJumpCitationHighlight();
                    }, 380);
                }, Math.max(200, holdMs || 1350));
            }

            const CITATION_BLOCK_TAGS = new Set([
                'P','DIV','LI','H1','H2','H3','H4','H5','H6','BLOCKQUOTE','PRE','TR','TD','TH','DT','DD','SECTION','ARTICLE','HEADER','FOOTER','HR'
            ]);

            function isCitationSkipElement(el) {
                if (!el || el.nodeType !== Node.ELEMENT_NODE) return false;
                if (el.hasAttribute && el.hasAttribute('hidden')) return true;
                const tag = el.tagName;
                if (tag === 'BUTTON' || tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT') return true;
                const cl = el.classList;
                if (!cl) return false;
                if (cl.contains('md-code-hdr')
                    || cl.contains('tl-chip-strip')
                    || cl.contains('tl-bubble-footer')
                    || cl.contains('tl-ref-row')
                    || cl.contains('tl-actions')
                    || cl.contains('tl-assistant-footer')
                    || cl.contains('tl-turn-meta')) {
                    return true;
                }
                if (cl.contains('md-mermaid-src')) {
                    const card = el.closest('.md-code-card');
                    if (!card || !card.classList.contains('show-source')) return true;
                }
                if (cl.contains('tl-prompt-collapse') && !cl.classList.contains('open')) return true;
                if (cl.contains('tl-activity-body')) {
                    const cluster = el.closest('.tl-activity-cluster');
                    if (cluster && !cluster.classList.contains('open')) return true;
                }
                if (cl.contains('tl-tool-collapse')) {
                    const trow = el.closest('.tl-tool-row');
                    if (trow && !trow.classList.contains('open')) return true;
                }
                if (cl.contains('tl-p-collapse')) {
                    const p = el.closest('.tl-p-panel');
                    if (p && !p.classList.contains('open')) return true;
                }
                if (cl.contains('tl-p-think-collapse')) {
                    const th = el.closest('.tl-p-think');
                    if (th && !th.classList.contains('open')) return true;
                }
                if (cl.contains('tl-p-tool-collapse')) {
                    const pt = el.closest('.tl-p-tool-well, .tl-p-tool-item');
                    if (pt && !pt.classList.contains('open')) return true;
                }
                if (cl.contains('tl-p-output-collapse')) {
                    const ow = el.closest('.tl-p-output-wrap');
                    if (ow && !ow.classList.contains('open')) return true;
                }
                return false;
            }

            function nearestCitationBlock(node, scopeEl) {
                let cur = node.parentElement;
                while (cur && cur !== scopeEl) {
                    if (CITATION_BLOCK_TAGS.has(cur.tagName)) return cur;
                    cur = cur.parentElement;
                }
                return scopeEl;
            }

            function buildCitationSearchIndex(scopeEl) {
                const chars = [];
                const map = [];
                let lastWasSpace = true;
                let prevBlock = null;
                const walker = document.createTreeWalker(
                    scopeEl,
                    NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT,
                    {
                        acceptNode: function(node) {
                            if (node.nodeType === Node.ELEMENT_NODE) {
                                if (isCitationSkipElement(node)) return NodeFilter.FILTER_REJECT;
                                if (node.tagName === 'BR') return NodeFilter.FILTER_ACCEPT;
                                return NodeFilter.FILTER_SKIP;
                            }
                            return NodeFilter.FILTER_ACCEPT;
                        }
                    }
                );
                let node;
                while ((node = walker.nextNode())) {
                    if (node.nodeType === Node.ELEMENT_NODE && node.tagName === 'BR') {
                        if (!lastWasSpace) {
                            chars.push(' ');
                            map.push(null);
                            lastWasSpace = true;
                        }
                        continue;
                    }
                    const val = node.nodeValue;
                    if (!val) continue;
                    const block = nearestCitationBlock(node, scopeEl);
                    if (prevBlock && prevBlock !== block && !lastWasSpace) {
                        chars.push(' ');
                        map.push(null);
                        lastWasSpace = true;
                    }
                    prevBlock = block;
                    for (let i = 0; i < val.length; i++) {
                        const code = val.charCodeAt(i);
                        const isWS = (code === 0x20 || code === 0x09 || code === 0x0A || code === 0x0D || code === 0x00A0);
                        if (isWS) {
                            if (!lastWasSpace) {
                                chars.push(' ');
                                map.push({ node: node, offset: i });
                                lastWasSpace = true;
                            }
                        } else {
                            chars.push(val.charAt(i));
                            map.push({ node: node, offset: i });
                            lastWasSpace = false;
                        }
                    }
                }
                if (chars.length && chars[chars.length - 1] === ' ') {
                    chars.pop();
                    map.pop();
                }
                return { text: chars.join(''), map: map };
            }

            function collapseCitationText(str) {
                return (str || '').replace(/\\s+/g, ' ').trim();
            }

            function stripInlineMarkdownForCitation(str) {
                let s = (str || '').replace(/\\[([^\\[\\]\\n]+)\\]\\([^\\)\\n]+\\)/g, '$1');
                s = s.replace(/\\*\\*|__|~~|`/g, '');
                return collapseCitationText(s);
            }

            function matchRangeFromSearchIndex(idxData, snippet, prefix, suffix) {
                const cSnippet = collapseCitationText(snippet);
                if (!cSnippet || !idxData.text) return null;
                const cPrefix = collapseCitationText(prefix);
                const cSuffix = collapseCitationText(suffix);
                const candidates = [];
                if (cPrefix && cSuffix) {
                    candidates.push({ needle: cPrefix + ' ' + cSnippet + ' ' + cSuffix, skip: cPrefix.length + 1, len: cSnippet.length });
                    candidates.push({ needle: cPrefix + cSnippet + cSuffix, skip: cPrefix.length, len: cSnippet.length });
                }
                if (cPrefix) {
                    candidates.push({ needle: cPrefix + ' ' + cSnippet, skip: cPrefix.length + 1, len: cSnippet.length });
                    candidates.push({ needle: cPrefix + cSnippet, skip: cPrefix.length, len: cSnippet.length });
                }
                if (cSuffix) {
                    candidates.push({ needle: cSnippet + ' ' + cSuffix, skip: 0, len: cSnippet.length });
                    candidates.push({ needle: cSnippet + cSuffix, skip: 0, len: cSnippet.length });
                }
                candidates.push({ needle: cSnippet, skip: 0, len: cSnippet.length });

                for (let i = 0; i < candidates.length; i++) {
                    const c = candidates[i];
                    const pos = idxData.text.indexOf(c.needle);
                    if (pos !== -1) {
                        const start = pos + c.skip;
                        const end = start + c.len;
                        let startPos = null;
                        let lastPos = null;
                        for (let k = start; k < end && k < idxData.map.length; k++) {
                            if (idxData.map[k]) {
                                if (!startPos) startPos = idxData.map[k];
                                lastPos = idxData.map[k];
                            }
                        }
                        if (startPos && lastPos) {
                            let endOffset = lastPos.offset + 1;
                            const txt = lastPos.node.nodeValue || '';
                            if (endOffset < txt.length) {
                                const prevCode = txt.charCodeAt(endOffset - 1);
                                const nextCode = txt.charCodeAt(endOffset);
                                if (prevCode >= 0xD800 && prevCode <= 0xDBFF && nextCode >= 0xDC00 && nextCode <= 0xDFFF) {
                                    endOffset += 1;
                                }
                            }
                            const range = document.createRange();
                            range.setStart(startPos.node, startPos.offset);
                            range.setEnd(lastPos.node, endOffset);
                            return range;
                        }
                    }
                }
                return null;
            }

            function findCitationRangeInRow(rowEl, citation) {
                if (!rowEl || !citation || !citation.snippet) return null;
                const idxData = buildCitationSearchIndex(rowEl);
                if (!idxData.text) return null;

                let r = matchRangeFromSearchIndex(idxData, citation.snippet, citation.prefix, citation.suffix);
                if (r) return r;

                const strippedSnippet = stripInlineMarkdownForCitation(citation.snippet);
                const strippedPrefix = stripInlineMarkdownForCitation(citation.prefix);
                const strippedSuffix = stripInlineMarkdownForCitation(citation.suffix);
                if (strippedSnippet && strippedSnippet !== collapseCitationText(citation.snippet)) {
                    r = matchRangeFromSearchIndex(idxData, strippedSnippet, strippedPrefix, strippedSuffix);
                    if (r) return r;
                }

                const lines = String(citation.snippet).split(/\\r?\\n/);
                for (let i = 0; i < lines.length; i++) {
                    const line = collapseCitationText(lines[i]);
                    if (line.length >= 8) {
                        r = matchRangeFromSearchIndex(idxData, line, '', '');
                        if (r) return r;
                    }
                    const sLine = stripInlineMarkdownForCitation(lines[i]);
                    if (sLine.length >= 8) {
                        r = matchRangeFromSearchIndex(idxData, sLine, '', '');
                        if (r) return r;
                    }
                }
                return null;
            }

            function findCitationMatchForJump(targetID, citation) {
                if (!citation || !citation.snippet || !String(citation.snippet).trim()) return null;
                const preferredEl = col.querySelector('[data-scroll-uuid="' + targetID + '"]') || col.querySelector('[data-turn-id="' + targetID + '"]');
                if (preferredEl) {
                    const r = findCitationRangeInRow(preferredEl, citation);
                    if (r) return { range: r, rowEl: preferredEl };
                }
                const turnID = citation.turnID || targetID;
                const turnRows = Array.from(col.querySelectorAll('.tl-row[data-turn-id="' + turnID + '"]'));
                const ordered = [];
                for (let i = 0; i < turnRows.length; i++) {
                    if (turnRows[i] === preferredEl) continue;
                    if (turnRows[i].querySelector('.tl-md-wrap')) ordered.push(turnRows[i]);
                }
                for (let i = 0; i < turnRows.length; i++) {
                    if (turnRows[i] === preferredEl) continue;
                    if (!turnRows[i].querySelector('.tl-md-wrap')) ordered.push(turnRows[i]);
                }
                for (let i = 0; i < ordered.length; i++) {
                    const r = findCitationRangeInRow(ordered[i], citation);
                    if (r) return { range: r, rowEl: ordered[i] };
                }
                return null;
            }

            function flashTargetImpl(targetID) {
                const el = col.querySelector('[data-scroll-uuid="' + targetID + '"]') || col.querySelector('[data-turn-id="' + targetID + '"]');
                if (!el) return;
                const flashEl = el.querySelector('.tl-user-bubble') || el;
                flashEl.classList.remove('tl-flash-hit');
                void flashEl.offsetWidth;
                flashEl.classList.add('tl-flash-hit');
            }

            function scrollToTargetImpl(targetID, animated, center, flash, citation) {
                const preferredEl = col.querySelector('[data-scroll-uuid="' + targetID + '"]') || col.querySelector('[data-turn-id="' + targetID + '"]');
                const citeMatch = findCitationMatchForJump(targetID, citation);
                const el = (citeMatch && citeMatch.rowEl) || preferredEl;
                if (!el) return;
                userDetached = true;
                clearCollapseAnchorForUserScroll();
                clearJumpCitationHighlight();

                if (citeMatch && citeMatch.range) {
                    const collapsedTextEl = citeMatch.rowEl.querySelector('.tl-user-text.collapsed');
                    if (collapsedTextEl) {
                        const rBox = citeMatch.range.getBoundingClientRect();
                        const cBox = collapsedTextEl.getBoundingClientRect();
                        if (rBox.bottom > cBox.bottom + 1 || rBox.height <= 0.5) {
                            const toggleBtn = citeMatch.rowEl.querySelector('button[data-tl-action="toggle-user-long"]');
                            if (toggleBtn) toggleBtn.click();
                        }
                    }
                    activeJumpCiteRange = citeMatch.range;
                    const rects = snapshotRangeRects(citeMatch.range);
                    const rawRangeRect = citeMatch.range.getBoundingClientRect();
                    let targetTopViewport = rawRangeRect.top;
                    let targetH = Math.max(0, rawRangeRect.height);
                    if ((!rawRangeRect || (rawRangeRect.width === 0 && rawRangeRect.height === 0)) && rects.length && rootEl) {
                        const rootRect = rootEl.getBoundingClientRect();
                        targetTopViewport = rootRect.top + rects[0].top;
                        targetH = rects[0].height;
                    }
                    const curY = window.scrollY || 0;
                    const vpH = window.innerHeight || 0;
                    const topDoc = curY + targetTopViewport;
                    const destY = center
                        ? (topDoc - Math.max(18, (vpH - Math.min(targetH, vpH * 0.65)) * 0.5))
                        : (topDoc - 24);
                    renderJumpCitationHighlightRects();
                    const anim = !!animated;
                    programmaticScrollUntil = Date.now() + (anim ? 980 : 120);
                    scheduleJumpCitationFade(2800);
                    const onDone = function() {
                        programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 80);
                        renderJumpCitationHighlightRects();
                        scheduleJumpCitationFade(1350);
                        scheduleMetrics();
                    };
                    if (window.__difSmoothScrollTo) {
                        window.__difSmoothScrollTo(destY, anim, { onDone: onDone });
                    } else {
                        window.scrollTo({ top: Math.max(0, destY), behavior: anim ? 'smooth' : 'auto' });
                        onDone();
                    }
                    scheduleMetrics();
                    return;
                }

                const anim = !!animated;
                const rect = el.getBoundingClientRect();
                const curY = window.scrollY || 0;
                const vpH = window.innerHeight || 0;
                const padTop = parseFloat(getComputedStyle(el).paddingTop || '0') || 0;
                const rowTopDoc = curY + rect.top + padTop;
                const rowHeightVis = Math.max(0, rect.height - padTop);
                let destY;
                if (center) {
                    destY = rowTopDoc - Math.max(18, (vpH - Math.min(rowHeightVis, vpH * 0.65)) * 0.5);
                } else {
                    destY = rowTopDoc - 14;
                }
                programmaticScrollUntil = Date.now() + (anim ? 980 : 120);
                const onDone = function() {
                    programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 80);
                    if (flash || (citation && citation.snippet)) flashTargetImpl(targetID);
                    scheduleMetrics();
                };
                if (window.__difSmoothScrollTo) {
                    window.__difSmoothScrollTo(destY, anim, { onDone: onDone });
                } else {
                    window.scrollTo({ top: Math.max(0, destY), behavior: anim ? 'smooth' : 'auto' });
                    onDone();
                }
                scheduleMetrics();
            }

            const RECONCILABLE_TAGS = new Set([
                'OL', 'UL', 'LI', 'BLOCKQUOTE', 'P', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6',
                'STRONG', 'B', 'EM', 'I', 'CODE', 'PRE', 'A', 'SPAN', 'DEL', 'S', 'SUB', 'SUP', 'DIV'
            ]);
            function syncElementAttrs(oldEl, newEl) {
                const oldAttrs = oldEl.attributes;
                for (let i = oldAttrs.length - 1; i >= 0; i--) {
                    const name = oldAttrs[i].name;
                    if (!newEl.hasAttribute(name)) oldEl.removeAttribute(name);
                }
                const newAttrs = newEl.attributes;
                for (let i = 0; i < newAttrs.length; i++) {
                    const attr = newAttrs[i];
                    if (oldEl.getAttribute(attr.name) !== attr.value) {
                        oldEl.setAttribute(attr.name, attr.value);
                    }
                }
            }
            function reconcileNodeChildren(oldParent, newParent) {
                const oldNodes = Array.from(oldParent.childNodes);
                const newNodes = Array.from(newParent.childNodes);
                const maxLen = Math.max(oldNodes.length, newNodes.length);
                for (let i = 0; i < maxLen; i++) {
                    if (i >= newNodes.length) {
                        oldParent.removeChild(oldNodes[i]);
                        continue;
                    }
                    if (i >= oldNodes.length) {
                        oldParent.appendChild(newNodes[i]);
                        continue;
                    }
                    const on = oldNodes[i];
                    const nn = newNodes[i];
                    if (on.nodeType === 3 && nn.nodeType === 3) {
                        if (on.nodeValue !== nn.nodeValue) {
                            on.nodeValue = nn.nodeValue;
                        }
                        continue;
                    }
                    if (on.nodeType === 1 && nn.nodeType === 1 && on.tagName === nn.tagName) {
                        if (on.outerHTML === nn.outerHTML) continue;
                        if (on.classList.contains('md-code-block') && nn.classList.contains('md-code-block')) {
                            const oldHead = on.querySelector(':scope > .md-code-head');
                            const newHead = nn.querySelector(':scope > .md-code-head');
                            const oldCode = on.querySelector(':scope > pre > code');
                            const newCode = nn.querySelector(':scope > pre > code');
                            if (oldHead && newHead && oldHead.outerHTML === newHead.outerHTML && oldCode && newCode) {
                                syncElementAttrs(on, nn);
                                syncElementAttrs(oldCode, newCode);
                                reconcileNodeChildren(oldCode, newCode);
                                continue;
                            }
                            oldParent.replaceChild(nn, on);
                            continue;
                        }
                        if (on.classList.contains('md-code-card') && nn.classList.contains('md-code-card') && !on.classList.contains('md-mermaid-card') && !nn.classList.contains('md-mermaid-card')) {
                            const wasWrapped = on.classList.contains('soft-wrap');
                            syncElementAttrs(on, nn);
                            reconcileNodeChildren(on, nn);
                            if (wasWrapped && window.__difSetCodeWrapState) {
                                window.__difSetCodeWrapState(on, true);
                            }
                            continue;
                        }
                        if (on.classList.contains('md-mermaid-card') && nn.classList.contains('md-mermaid-card')) {
                            const wasShowSource = on.classList.contains('show-source');
                            const wasWrapped = on.classList.contains('soft-wrap');
                            oldParent.replaceChild(nn, on);
                            if (wasShowSource) {
                                nn.classList.add('show-source');
                                const srcBtn = nn.querySelector(':scope > .md-code-hdr button[data-action="toggle-mermaid-src"]');
                                if (srcBtn) {
                                    srcBtn.textContent = srcBtn.getAttribute('data-label-diag') || 'Diagram';
                                }
                            }
                            if (wasWrapped && window.__difSetCodeWrapState) {
                                window.__difSetCodeWrapState(nn, true);
                            }
                            continue;
                        }
                        if (on.classList.contains('md-table-card') || on.classList.contains('md-mermaid-card')) {
                            oldParent.replaceChild(nn, on);
                            continue;
                        }
                        if (RECONCILABLE_TAGS.has(on.tagName)) {
                            syncElementAttrs(on, nn);
                            reconcileNodeChildren(on, nn);
                            continue;
                        }
                    }
                    oldParent.replaceChild(nn, on);
                }
            }
            function patchRowHTML(el, nextHTML, hadRowBefore) {
                if (!hadRowBefore) {
                    el.innerHTML = nextHTML;
                    return;
                }
                if (el.innerHTML === nextHTML) return;
                if (el.children.length === 1 && el.firstElementChild && el.firstElementChild.classList.contains('tl-md-wrap')) {
                    const tpl = document.createElement('template');
                    tpl.innerHTML = nextHTML;
                    if (tpl.content.children.length === 1) {
                        const oldWrap = el.firstElementChild;
                        const newWrap = tpl.content.firstElementChild;
                        if (newWrap && newWrap.classList.contains('tl-md-wrap')) {
                            syncElementAttrs(oldWrap, newWrap);
                            if (oldWrap.children.length === 1 && newWrap.children.length === 1) {
                                const oldMd = oldWrap.firstElementChild;
                                const newMd = newWrap.firstElementChild;
                                if (oldMd && newMd && oldMd.classList.contains('dif-md') && newMd.classList.contains('dif-md')) {
                                    reconcileNodeChildren(oldMd, newMd);
                                    return;
                                }
                            }
                        }
                    }
                }
                el.innerHTML = nextHTML;
            }
            let subWarmTimer = 0;
            let subWarmProbe = null;
            let subWarmRaf = 0;
            let didPredecodeSymbolMasks = false;
            const warmedSubagentDisplayStyles = new Set();

            function cancelSubagentWarmup() {
                if (subWarmTimer) { clearTimeout(subWarmTimer); subWarmTimer = 0; }
                if (subWarmRaf) { cancelAnimationFrame(subWarmRaf); subWarmRaf = 0; }
                if (subWarmProbe && subWarmProbe.parentNode) {
                    subWarmProbe.parentNode.removeChild(subWarmProbe);
                }
                subWarmProbe = null;
            }

            function predecodeSymbolMaskAssetsOnce() {
                if (didPredecodeSymbolMasks) return;
                didPredecodeSymbolMasks = true;
                const styleEl = document.getElementById('dif-sf-symbols');
                const cssText = styleEl ? (styleEl.textContent || '') : '';
                if (!cssText) return;
                const prefix = "url('data:image/png;base64,";
                let pos = 0;
                while (true) {
                    const start = cssText.indexOf(prefix, pos);
                    if (start === -1) break;
                    const dataStart = start + 5;
                    const end = cssText.indexOf("')", dataStart);
                    if (end === -1) break;
                    const img = new Image();
                    img.src = cssText.slice(dataStart, end);
                    if (typeof img.decode === 'function') {
                        img.decode().catch(function(){});
                    }
                    pos = end + 2;
                }
            }

            function scheduleSubagentAndMaskWarmup(displayStyleKey, retryCount) {
                const styleKey = displayStyleKey || (rootEl && rootEl.classList.contains('tl-style-text') ? 'text' : 'panels');
                const attempt = retryCount || 0;
                if (isTimelineSuspended()) return;
                predecodeSymbolMaskAssetsOnce();
                if (warmedSubagentDisplayStyles.has(styleKey)) return;
                if (subWarmTimer) { clearTimeout(subWarmTimer); subWarmTimer = 0; }
                subWarmTimer = setTimeout(function(){
                    subWarmTimer = 0;
                    if (isTimelineSuspended()) return;
                    if (window.__difIsProgrammaticScrolling || window.__difIsChasingBottom || chaseRaf) {
                        if (attempt < 6) {
                            scheduleSubagentAndMaskWarmup(styleKey, attempt + 1);
                        }
                        return;
                    }
                    if (!rootEl || warmedSubagentDisplayStyles.has(styleKey)) return;
                    cancelSubagentWarmup();
                    warmedSubagentDisplayStyles.add(styleKey);
                    const probe = document.createElement('div');
                    probe.setAttribute('aria-hidden', 'true');
                    probe.setAttribute('data-dif-prewarm', 'subagent');
                    probe.style.cssText = 'position:fixed;left:0;top:0;width:320px;opacity:0.015;pointer-events:none;user-select:none;-webkit-user-select:none;z-index:0;contain:layout style;';
                    probe.innerHTML = ''
                        + '<div class="tl-subagent-group">'
                        +   '<div class="tl-subagent-group-hdr">'
                        +     '<span style="display:inline-flex;align-items:center;gap:6px;"><span class="tl-svg sf-i-point-3-connected-trianglepath-dotted-medium" style="width:12px;height:12px;"></span><span>Subagent</span></span>'
                        +     '<span class="tl-subagent-group-hint">点击预览详情</span>'
                        +   '</div>'
                        +   '<div class="tl-subagent-group-list">'
                        +     '<div class="tl-subagent-card embedded">'
                        +       '<button type="button" class="tl-sub-hdr">'
                        +         '<span class="tl-svg sf-i-checkmark-circle-fill-medium" style="width:12px;height:12px;"></span>'
                        +         '<span class="tl-sub-title">Subagent 任务预热 Warmup</span>'
                        +         '<span class="tl-sub-badge indigo">research</span>'
                        +         '<span class="tl-sub-badge accent">model</span>'
                        +         '<span class="tl-spacer"></span>'
                        +         '<span class="tl-sub-stat">1.2k 3.4s</span>'
                        +         '<span class="tl-p-sub-pill">已完成</span>'
                        +         '<span class="tl-p-sub-preview">预览 <span class="tl-svg sf-i-chevron-right-bold" style="width:9.5px;height:9.5px;"></span></span>'
                        +         '<span class="tl-sub-status">已完成 <span class="tl-svg sf-i-chevron-right-medium" style="width:9.5px;height:9.5px;"></span></span>'
                        +       '</button>'
                        +       '<button type="button" class="tl-p-sub-snippet">'
                        +         '<span class="tl-p-sub-snippet-txt">子代理结果预览摘要内容 Subagent result preview snippet.</span>'
                        +         '<span class="tl-p-sub-snippet-icon"><span class="tl-svg sf-i-doc-text-magnifyingglass-semibold" style="width:10.5px;height:10.5px;"></span></span>'
                        +       '</button>'
                        +       '<button type="button" class="tl-sub-snippet">子代理结果摘要 Subagent snippet</button>'
                        +     '</div>'
                        +   '</div>'
                        + '</div>'
                        + '<div class="tl-subagent-card standalone">'
                        +   '<button type="button" class="tl-sub-hdr">'
                        +     '<span class="tl-svg sf-i-exclamationmark-triangle-fill-medium" style="width:12px;height:12px;"></span>'
                        +     '<span class="tl-svg sf-i-slash-circle-medium" style="width:12px;height:12px;"></span>'
                        +     '<span class="tl-svg sf-i-clock-fill-medium" style="width:12px;height:12px;"></span>'
                        +     '<span class="tl-sub-title">Standalone</span>'
                        +   '</button>'
                        + '</div>';
                    rootEl.appendChild(probe);
                    subWarmProbe = probe;
                    subWarmRaf = requestAnimationFrame(function(){
                        subWarmRaf = requestAnimationFrame(function(){
                            subWarmRaf = 0;
                            if (subWarmProbe === probe) {
                                if (probe.parentNode) probe.parentNode.removeChild(probe);
                                subWarmProbe = null;
                            }
                        });
                    });
                }, 48);
            }

            scheduleSubagentAndMaskWarmup('panels', 0);
            let earlierLoadingTimer = 0;
            function clearEarlierLoadingTimer() {
                if (earlierLoadingTimer) {
                    clearTimeout(earlierLoadingTimer);
                    earlierLoadingTimer = 0;
                }
            }
            function resetEarlierBannerLoadingImpl() {
                clearEarlierLoadingTimer();
                const btns = col ? col.querySelectorAll('.tl-earlier-banner .tl-pill-btn') : [];
                btns.forEach(function(b){
                    b.disabled = false;
                    b.classList.remove('is-loading');
                    const defLbl = b.getAttribute('data-label-default');
                    const lbl = b.querySelector('.tl-btn-label');
                    if (defLbl && lbl) lbl.textContent = defLbl;
                });
            }
            function beginEarlierBannerLoading(clickedBtn) {
                clearEarlierLoadingTimer();
                const banner = clickedBtn.closest('.tl-earlier-banner');
                const btns = banner ? banner.querySelectorAll('.tl-pill-btn') : [clickedBtn];
                btns.forEach(function(b){
                    b.disabled = true;
                });
                clickedBtn.classList.add('is-loading');
                const loadingLbl = clickedBtn.getAttribute('data-label-loading');
                const lbl = clickedBtn.querySelector('.tl-btn-label');
                if (loadingLbl && lbl) lbl.textContent = loadingLbl;
                earlierLoadingTimer = setTimeout(function(){
                    earlierLoadingTimer = 0;
                    const stillLoading = col && col.querySelector('.tl-earlier-banner .tl-pill-btn.is-loading');
                    if (stillLoading) {
                        resetEarlierBannerLoadingImpl();
                        post({
                            type: 'timelineError',
                            stage: 'loadEarlierTimeout',
                            message: 'load-earlier action timed out before patch removed loading state'
                        });
                    }
                }, 8000);
            }
            function patchTouchesEarlierBanner(patch) {
                if (!patch) return false;
                if (patch.threadChanged || patch.fullResync) return true;
                if (patch.removals && patch.removals.some(function(k){ return typeof k === 'string' && k.indexOf('earlier-') === 0; })) return true;
                if (patch.upserts && patch.upserts.some(function(u){ return u && typeof u.key === 'string' && u.key.indexOf('earlier-') === 0; })) return true;
                return false;
            }

            window.__difTimeline = {
                setSuspended: function(suspended) {
                    const next = !!suspended;
                    almaHostSuspended = next;
                    document.documentElement.classList.toggle('alma-suspended', next);
                    if (isTimelineSuspended()) {
                        cancelSubagentWarmup();
                        if (orbTimer) { clearTimeout(orbTimer); orbTimer = 0; }
                        if (orbRaf) { cancelAnimationFrame(orbRaf); orbRaf = 0; }
                        if (runningTimerInterval) { clearInterval(runningTimerInterval); runningTimerInterval = 0; }
                    } else {
                        syncThinkRevealEngine();
                        syncOrbEngine(true);
                        syncRunningTimerEngine();
                    }
                },
                markUserDetached: function() { detachFromBottomForUser(true); },
                onUserCancelledScroll: function() { detachFromBottomForUser(true); },
                applyPatch: function(patch) {
                    try {
                    if (typeof patch.threadID === 'string') {
                        activeThreadID = patch.threadID;
                    }
                    if (typeof patch.threadGen === 'number') {
                        activeThreadGen = patch.threadGen;
                    } else if (patch.threadChanged) {
                        activeThreadGen++;
                    }
                    if (patch.threadChanged) {
                        lastPostedContextTurnID = null;
                    }
                    const postScroll = patch.postPatchScroll || null;
                    const isPostScrollBottom = !!(postScroll && postScroll.mode === 'bottom');
                    const isSendScrollBottom = !!(isPostScrollBottom && postScroll.fromSend);
                    if (isPostScrollBottom) {
                        userDetached = false;
                    }
                    const prePatchViewH = window.innerHeight || 0;
                    const prePatchScrollY = window.scrollY || 0;
                    const prePatchDocH = document.documentElement.scrollHeight || 0;
                    const prePatchNatDocH = naturalDocumentHeight();
                    const prePatchMaxScroll = Math.max(0, prePatchDocH - prePatchViewH);
                    const prePatchDistFromBottom = Math.max(0, prePatchMaxScroll - prePatchScrollY);
                    const wasChasingBottom = chaseRaf !== 0 || !!window.__difIsChasingBottom || !!window.__difIsScrollingToBottom;
                    const wasNearBottom = !userDetached && (isNearBottomNow() || wasChasingBottom || isPostScrollBottom);
                    function findLastNonFooterContentRow() {
                        let cur = col ? col.lastElementChild : null;
                        while (cur) {
                            if (!cur.classList.contains('tl-row-running-bar')
                                && !cur.querySelector(':scope > .tl-p-running-bar')
                                && !cur.querySelector(':scope > .tl-assistant-footer')) {
                                return cur;
                            }
                            cur = cur.previousElementSibling;
                        }
                        return null;
                    }
                    let preLastContentRow = null;
                    let preLastContentBottomDocY = 0;
                    let removedRunningBar = false;
                    let prevBarInfo = null;
                    if (!patch.threadChanged && !patch.initialPlacement) {
                        preLastContentRow = findLastNonFooterContentRow();
                        if (preLastContentRow) {
                            preLastContentBottomDocY = prePatchScrollY + preLastContentRow.getBoundingClientRect().bottom;
                        }
                        const beforeBar = col.querySelector('.tl-p-running-bar');
                        if (beforeBar) {
                            const rect = beforeBar.getBoundingClientRect();
                            prevBarInfo = {
                                turnID: beforeBar.getAttribute('data-turn-id') || '',
                                visualTop: rect.top,
                                wasPinned: beforeBar.classList.contains('is-pinned')
                            };
                        }
                    }
                    const upsertKeys = new Set();
                    if (patch.upserts) {
                        for (let i = 0; i < patch.upserts.length; i++) {
                            upsertKeys.add(patch.upserts[i].key);
                        }
                    }
                    const hadExistingRowsBeforePatch = rowsByKey.size > 0;
                    const orderIndexMap = new Map();
                    let firstExistingOrderIdx = -1;
                    let hasPrependedRows = false;
                    if (patch.order) {
                        for (let i = 0; i < patch.order.length; i++) {
                            const k = patch.order[i];
                            orderIndexMap.set(k, i);
                            if (firstExistingOrderIdx === -1 && rowsByKey.has(k)) {
                                firstExistingOrderIdx = i;
                            }
                        }
                        if (hadExistingRowsBeforePatch && firstExistingOrderIdx > 0) {
                            for (let i = 0; i < firstExistingOrderIdx; i++) {
                                if (!rowsByKey.has(patch.order[i])) {
                                    hasPrependedRows = true;
                                    break;
                                }
                            }
                        }
                    }
                    const isFullResync = !!patch.fullResync && !patch.threadChanged;
                    const prevResyncScrollY = isFullResync ? (window.scrollY || 0) : 0;
                    const prevResyncNearBottom = isFullResync ? (!userDetached && isNearBottomNow()) : false;
                    const shouldAnchorScroll = !patch.threadChanged
                        && !isFullResync
                        && !patch.initialPlacement
                        && !isPostScrollBottom
                        && patch.order
                        && (userDetached || !wasNearBottom || hasPrependedRows || (patch.postPatchScroll && patch.postPatchScroll.mode !== 'bottom'));
                    let anchorEl = null;
                    let anchorBeforeTop = 0;
                    if (shouldAnchorScroll) {
                        const keepKeys = new Set(patch.order);
                        const children = col.children;
                        let fallbackEl = null;
                        let fallbackTop = 0;
                        for (let i = 0; i < children.length; i++) {
                            const ch = children[i];
                            const k = ch.getAttribute('data-row-key');
                            if (!k || !keepKeys.has(k)) continue;
                            const r = ch.getBoundingClientRect();
                            if (r.bottom <= 2) continue;
                            if (!fallbackEl) {
                                fallbackEl = ch;
                                fallbackTop = r.top;
                            }
                            if (!upsertKeys.has(k)) {
                                anchorEl = ch;
                                anchorBeforeTop = r.top;
                                break;
                            }
                        }
                        if (!anchorEl && fallbackEl) {
                            anchorEl = fallbackEl;
                            anchorBeforeTop = fallbackTop;
                        }
                    }

                    if (patch.displayStyle) {
                        const isPanels = patch.displayStyle === 'panels';
                        rootEl.classList.toggle('tl-style-panels', isPanels);
                        rootEl.classList.toggle('tl-style-text', !isPanels);
                    }
                    if (patch.themeCSS) {
                        const st = document.getElementById('dif-theme-vars');
                        if (st) st.textContent = patch.themeCSS;
                        cachedOrbTheme = null;
                    }
                    const reducedMotion = document.hidden || (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
                    const spacerWillShrink = !!(patch.geometry && typeof patch.geometry.bottomSpacerHeight === 'number' && patch.geometry.bottomSpacerHeight < (spacerAnimState.curH - 0.5));
                    const nearBottomClampRisk = (prePatchScrollY + prePatchViewH) >= (prePatchNatDocH - 400)
                        || (patch.removals && patch.removals.length > 0)
                        || collapseFloorH > 0.25
                        || !!activeCollapseAnchor
                        || spacerWillShrink;
                    const hasScrollClampGuard = !patch.threadChanged
                        && !patch.initialPlacement
                        && prePatchScrollY > 0.5
                        && nearBottomClampRisk
                        && ((patch.removals && patch.removals.length > 0) || (patch.upserts && patch.upserts.length > 0) || spacerWillShrink);
                    const prevFloorBeforeGuard = collapseFloorH;
                    const guardFloorTarget = hasScrollClampGuard ? Math.ceil(collapseFloorH + prePatchDocH) : 0;
                    if (hasScrollClampGuard) {
                        setCollapseFloorHeight(guardFloorTarget);
                    }
                    deferCollapseAnchorApply = true;
                    if (patch.geometry) {
                        geometryLayoutConfig = {
                            modeMaxContentWidth: patch.geometry.modeMaxContentWidth || 0,
                            fixedHorizontalPadding: patch.geometry.fixedHorizontalPadding,
                            baseLeadingInset: patch.geometry.baseLeadingInset,
                            baseTrailingInset: patch.geometry.baseTrailingInset,
                            scrollerBottomInset: patch.geometry.scrollerBottomInset || 0
                        };
                        col.style.marginLeft = patch.geometry.columnOriginX + 'px';
                        col.style.width = patch.geometry.contentWidth + 'px';
                        col.style.paddingTop = patch.geometry.topPadding + 'px';
                        const nextSpacerH = patch.geometry.bottomSpacerHeight;
                        const nextToken = patch.geometry.bottomInsetAnimationToken || 0;
                        const animDurationMs = patch.geometry.bottomInsetAnimationDurationMs || 0;
                        const tokenChanged = nextToken !== spacerAnimState.lastToken;
                        spacerAnimState.lastToken = nextToken;
                        const snapSpacer = !!patch.threadChanged || !!patch.initialPlacement || !spacerAnimState.initialized || reducedMotion;
                        if (snapSpacer) {
                            stopSpacerAnim();
                            spacerAnimState.fromH = nextSpacerH;
                            spacerAnimState.curH = nextSpacerH;
                            spacerAnimState.targetH = nextSpacerH;
                            spacerAnimState.initialized = true;
                            spacer.style.height = nextSpacerH + 'px';
                        } else if (tokenChanged) {
                            if (animDurationMs > 0 && Math.abs(nextSpacerH - spacerAnimState.curH) > 0.5) {
                                startSpacerAnim(nextSpacerH, animDurationMs);
                            } else {
                                stopSpacerAnim();
                                spacerAnimState.fromH = nextSpacerH;
                                spacerAnimState.curH = nextSpacerH;
                                spacerAnimState.targetH = nextSpacerH;
                                spacer.style.height = nextSpacerH + 'px';
                            }
                        } else if (spacerAnimState.raf) {
                            if (Math.abs(nextSpacerH - spacerAnimState.targetH) > 0.1) {
                                const nowPerf = performance.now();
                                const elapsed = Math.max(0, nowPerf - spacerAnimState.startTime);
                                spacerAnimState.fromH = spacerAnimState.curH;
                                spacerAnimState.targetH = nextSpacerH;
                                spacerAnimState.durationMs = Math.max(80, (spacerAnimState.durationMs || 200) - elapsed);
                                spacerAnimState.startTime = nowPerf;
                            }
                        } else {
                            spacerAnimState.fromH = nextSpacerH;
                            spacerAnimState.curH = nextSpacerH;
                            spacerAnimState.targetH = nextSpacerH;
                            spacer.style.height = nextSpacerH + 'px';
                        }
                    }
                    const canTrackFoldTransition = !patch.threadChanged
                        && !patch.fullResync
                        && !patch.initialPlacement
                        && (!patch.postPatchScroll || patch.postPatchScroll.mode === 'bottom');
                    const canAnimateLiveMotion = canTrackFoldTransition && !reducedMotion;
                    const removedFoldableHeightByTurn = new Map();
                    const removedFoldableRunsByTurn = new Map();
                    const firstRemovedTopByTurn = new Map();
                    const newlyInsertedRows = [];
                    const newFoldFirstIDsByTurn = new Map();
                    if (patch.upserts && patch.upserts.length) {
                        for (let ui = 0; ui < patch.upserts.length; ui++) {
                            const pu = patch.upserts[ui];
                            if (!pu || rowsByKey.has(pu.key) || !pu.turnID || !pu.key) continue;
                            const foldPrefix = 'pblk-' + pu.turnID + '-foldable-activity-';
                            if (pu.key.indexOf(foldPrefix) === 0) {
                                const fid = pu.key.slice(foldPrefix.length);
                                if (fid) {
                                    let fset = newFoldFirstIDsByTurn.get(pu.turnID);
                                    if (!fset) {
                                        fset = new Set();
                                        newFoldFirstIDsByTurn.set(pu.turnID, fset);
                                    }
                                    fset.add(fid);
                                }
                            }
                        }
                    }
                    if (patch.threadChanged) {
                        hideActivityTimeTooltip();
                        if (window.__difCancelSmoothScroll) window.__difCancelSmoothScroll();
                        if (collapseSpringRaf) { cancelAnimationFrame(collapseSpringRaf); collapseSpringRaf = 0; }
                        activeCollapseSprings.clear();
                        activeCollapseAnchor = null;
                        setCollapseFloorHeight(0);
                        animatedUserEntryIDs.clear();
                        clearAllPendingUserBubbleEntries();
                        if (thinkRevealRaf) { cancelAnimationFrame(thinkRevealRaf); thinkRevealRaf = 0; }
                        thinkRevealProgress.clear();
                        thinkBoxChaseMap.forEach(function(st){ if (st && st.raf) cancelAnimationFrame(st.raf); });
                        thinkBoxChaseMap.clear();
                        col.innerHTML = '';
                        rowsByKey.clear();
                        userDetached = false;
                        isCitationAnnotating = false;
                        if (citeHlLayer) citeHlLayer.innerHTML = '';
                        clearJumpCitationHighlight();
                        savedSelectionRange = null;
                        savedSelectionRects = [];
                    } else if (isFullResync) {
                        hideActivityTimeTooltip();
                        if (window.__difCancelSmoothScroll) window.__difCancelSmoothScroll();
                        if (collapseSpringRaf) { cancelAnimationFrame(collapseSpringRaf); collapseSpringRaf = 0; }
                        activeCollapseSprings.clear();
                        activeCollapseAnchor = null;
                        setCollapseFloorHeight(0);
                        col.innerHTML = '';
                        rowsByKey.clear();
                    } else if (patch.removals && patch.removals.length) {
                        if (canTrackFoldTransition) {
                            const removalKeySet = new Set(patch.removals);
                            const runAnchorByNode = new WeakMap();
                            function extractFoldItemID(rowKey, turnID) {
                                if (!rowKey || !turnID) return '';
                                const prefix = 'pblk-' + turnID + '-';
                                if (rowKey.indexOf(prefix) !== 0) return '';
                                let rest = rowKey.slice(prefix.length);
                                if (rest.indexOf('foldable-activity-') === 0) {
                                    rest = rest.slice('foldable-activity-'.length);
                                }
                                return rest;
                            }
                            function measureRemovedFoldableBodyH(node) {
                                const tp = node.querySelector(':scope > .tl-p-panel.tl-p-tool-panel');
                                if (tp) {
                                    const firstHdr = tp.querySelector('.tl-p-tool-hdr');
                                    const hdrH = firstHdr ? firstHdr.getBoundingClientRect().height : 34;
                                    return Math.max(0, tp.getBoundingClientRect().height - hdrH);
                                }
                                const ap = node.querySelector(':scope > .tl-p-panel[data-panel-activity-id]');
                                if (ap) {
                                    const box = ap.querySelector(':scope > .tl-p-collapse');
                                    return box ? Math.max(0, box.getBoundingClientRect().height) : 0;
                                }
                                const th = node.querySelector(':scope > .tl-p-think');
                                if (th) {
                                    const box = th.querySelector(':scope > .tl-p-think-collapse');
                                    return box ? Math.max(0, box.getBoundingClientRect().height) : 0;
                                }
                                return 0;
                            }
                            function isFoldableNode(n) {
                                return !!(n && n.querySelector(':scope > .tl-p-panel.tl-p-tool-panel, :scope > .tl-p-panel.tone-tool, :scope > .tl-p-panel[data-panel-activity-id], :scope > .tl-p-think'));
                            }
                            for (const rk of patch.removals) {
                                const node = rowsByKey.get(rk);
                                if (!node) continue;
                                const turnID = node.getAttribute('data-turn-id');
                                if (!turnID || !isFoldableNode(node)) continue;
                                let head = node;
                                while (head.previousElementSibling) {
                                    const prevSib = head.previousElementSibling;
                                    const prevKey = prevSib.getAttribute('data-row-key');
                                    if (!prevKey || !removalKeySet.has(prevKey)) break;
                                    if (prevSib.getAttribute('data-turn-id') !== turnID || !isFoldableNode(prevSib)) break;
                                    head = prevSib;
                                }
                                const expH = measureRemovedFoldableBodyH(node);
                                const rRect = node.getBoundingClientRect();
                                let run = runAnchorByNode.get(head);
                                if (!run) {
                                    const headKey = head.getAttribute('data-row-key') || '';
                                    const prevHost = head.previousElementSibling;
                                    const prevHostKey = (prevHost && prevHost.getAttribute('data-turn-id') === turnID)
                                        ? (prevHost.getAttribute('data-row-key') || '')
                                        : '';
                                    const hostRowKey = (prevHostKey && !removalKeySet.has(prevHostKey)) ? prevHostKey : '';
                                    run = {
                                        firstID: extractFoldItemID(headKey, turnID),
                                        hostRowKey: hostRowKey,
                                        top: head.getBoundingClientRect().top,
                                        expandedH: 0,
                                        consumed: false
                                    };
                                    runAnchorByNode.set(head, run);
                                    let list = removedFoldableRunsByTurn.get(turnID);
                                    if (!list) {
                                        list = [];
                                        removedFoldableRunsByTurn.set(turnID, list);
                                    }
                                    list.push(run);
                                }
                                run.expandedH += expH;
                                if (rRect.height > 0.5 && expH >= 4) {
                                    if (!firstRemovedTopByTurn.has(turnID)) {
                                        firstRemovedTopByTurn.set(turnID, run.top);
                                    }
                                    removedFoldableHeightByTurn.set(turnID, (removedFoldableHeightByTurn.get(turnID) || 0) + expH);
                                }
                            }
                        }
                        for (const rk of patch.removals) {
                            const node = rowsByKey.get(rk);
                            if (node) {
                                if (node.classList.contains('tl-row-running-bar') || node.querySelector(':scope > .tl-p-running-bar')) {
                                    removedRunningBar = true;
                                }
                                if (node.parentNode) node.parentNode.removeChild(node);
                            }
                            rowsByKey.delete(rk);
                        }
                        activeCollapseSprings.forEach(function(st, sk) {
                            if (!st || !st.box || !st.box.isConnected) {
                                activeCollapseSprings.delete(sk);
                            }
                        });
                        if (activeCollapseAnchor && (!activeCollapseAnchor.headerEl || !activeCollapseAnchor.headerEl.isConnected)) {
                            activeCollapseAnchor = null;
                        }
                    }

                    if (patch.upserts && patch.upserts.length) {
                        const nowPerf = performance.now();
                        for (const u of patch.upserts) {
                            let el = rowsByKey.get(u.key);
                            const hadRowBefore = !!el;
                            const prevClusterHeights = new Map();
                            const prevToolHeights = new Map();
                            const prevPromptHeights = new Map();
                            const prevPanelActHeights = new Map();
                            const prevPanelThinkHeights = new Map();
                            const prevPanelToolHeights = new Map();
                            const prevPanelOutputHeights = new Map();
                            const prevFilesHeights = new Map();
                            const prevReqHeights = new Map();
                            const prevPanelToolIDs = new Set();
                            const prevPanelToolSprings = new Map();
                            const prevTextToolIDs = new Set();
                            const prevTextToolSprings = new Map();
                            const prevSubagentIDs = new Set();
                            const prevSubagentSprings = new Map();
                            let prevRowGrow = null;
                            let prevUncollapsiblePanelH = 0;
                            let prevUncollapsiblePanelTop = undefined;
                            let prevSubagentStandaloneH = 0;
                            let prevSubagentPanelH = 0;
                            if (el) {
                                const existingRowSpring = activeCollapseSprings.get('grow-row:' + u.key);
                                if (existingRowSpring && existingRowSpring.isGrow) {
                                    prevRowGrow = { curH: existingRowSpring.curH, vel: existingRowSpring.vel, keepOpacity: existingRowSpring.keepOpacity, fixedTop: existingRowSpring.fixedTop };
                                }
                                const prevToolPanel = el.querySelector(':scope > .tl-p-panel.tl-p-tool-panel');
                                if (prevToolPanel) {
                                    const prevToolRect = prevToolPanel.getBoundingClientRect();
                                    prevUncollapsiblePanelH = prevToolRect.height;
                                    prevUncollapsiblePanelTop = prevToolRect.top;
                                }
                                const prevStandaloneSub = el.querySelector(':scope > .tl-subagent-card.standalone');
                                if (prevStandaloneSub) {
                                    prevSubagentStandaloneH = prevStandaloneSub.getBoundingClientRect().height;
                                    prevSubagentPanelH = prevSubagentStandaloneH;
                                } else {
                                    const prevSubGroup = el.querySelector(':scope > .tl-subagent-group');
                                    if (prevSubGroup) {
                                        prevSubagentPanelH = prevSubGroup.getBoundingClientRect().height;
                                    }
                                }
                                el.querySelectorAll('.tl-subagent-card[data-subagent-id]').forEach(function(sc){
                                    const sid = sc.getAttribute('data-subagent-id');
                                    if (sid) {
                                        prevSubagentIDs.add(sid);
                                        const gs = activeCollapseSprings.get('grow-sub:' + sid);
                                        if (gs && gs.isGrow) prevSubagentSprings.set(sid, { curH: gs.curH, vel: gs.vel });
                                    }
                                });
                                el.querySelectorAll('.tl-activity-cluster[data-cluster-id]').forEach(function(c){
                                    const cid = c.getAttribute('data-cluster-id');
                                    const body = c.querySelector(':scope > .tl-activity-body');
                                    const hdr = c.querySelector(':scope > .tl-activity-hdr') || c;
                                    if (cid && body) prevClusterHeights.set(cid, { h: body.getBoundingClientRect().height, wasOpen: c.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                });
                                el.querySelectorAll('.tl-tool-row[data-tool-row-id]').forEach(function(tr){
                                    const tid = tr.getAttribute('data-tool-row-id');
                                    if (tid) {
                                        prevTextToolIDs.add(tid);
                                        const gs = activeCollapseSprings.get('grow-trow:' + tid);
                                        if (gs && gs.isGrow) prevTextToolSprings.set(tid, { curH: gs.curH, vel: gs.vel });
                                    }
                                    const box = tr.querySelector(':scope > .tl-tool-collapse');
                                    const hdr = tr.querySelector(':scope > .tl-tool-hdr') || tr;
                                    if (tid && box) prevToolHeights.set(tid, { h: box.getBoundingClientRect().height, wasOpen: tr.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                });
                                el.querySelectorAll('.tl-prompt-collapse[data-full-prompt]').forEach(function(pb){
                                    const pk = pb.getAttribute('data-full-prompt');
                                    const hdr = pb.closest('.tl-user-bubble') || pb;
                                    if (pk) prevPromptHeights.set(pk, { h: pb.getBoundingClientRect().height, wasOpen: pb.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                });
                                el.querySelectorAll('.tl-p-panel[data-panel-activity-id]').forEach(function(p){
                                    const pid = p.getAttribute('data-panel-activity-id');
                                    const box = p.querySelector(':scope > .tl-p-collapse');
                                    const hdr = p.querySelector(':scope > .tl-p-hdr') || p;
                                    if (pid && box) prevPanelActHeights.set(pid, { h: box.getBoundingClientRect().height, wasOpen: p.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                });
                                el.querySelectorAll('.tl-p-think[data-panel-think-id]').forEach(function(th){
                                    const pid = th.getAttribute('data-panel-think-id');
                                    const box = th.querySelector(':scope > .tl-p-think-collapse');
                                    const hdr = th.querySelector(':scope > .tl-p-think-pill') || th;
                                    if (pid && box) prevPanelThinkHeights.set(pid, { h: box.getBoundingClientRect().height, wasOpen: th.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                    const tbox = th.querySelector(':scope > .tl-p-think-collapse .tl-p-think-box.live');
                                    if (pid && tbox) {
                                        let st = thinkBoxChaseMap.get(pid);
                                        if (!st) {
                                            st = { pos: tbox.scrollTop || 0, target: 0, vel: 0, raf: 0, lastAt: 0, detached: false, progUntil: 0, box: tbox };
                                            thinkBoxChaseMap.set(pid, st);
                                        } else {
                                            st.pos = tbox.scrollTop || st.pos;
                                        }
                                    }
                                });
                                el.querySelectorAll('[data-panel-tool-id]').forEach(function(pt){
                                    const pid = pt.getAttribute('data-panel-tool-id');
                                    if (pid) {
                                        prevPanelToolIDs.add(pid);
                                        const gs = activeCollapseSprings.get('grow-ptool:' + pid);
                                        if (gs && gs.isGrow) prevPanelToolSprings.set(pid, { curH: gs.curH, vel: gs.vel });
                                    }
                                    const box = pt.querySelector(':scope > .tl-p-tool-collapse');
                                    const hdr = pt.querySelector(':scope > .tl-p-tool-hdr') || pt;
                                    if (pid && box) prevPanelToolHeights.set(pid, { h: box.getBoundingClientRect().height, wasOpen: pt.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                });
                                el.querySelectorAll('.tl-p-output-wrap[data-panel-output-id]').forEach(function(ow){
                                    const pid = ow.getAttribute('data-panel-output-id');
                                    const box = ow.querySelector(':scope > .tl-p-output-collapse');
                                    const hdr = ow.querySelector(':scope > .tl-p-output-toggle') || ow;
                                    if (pid && box) prevPanelOutputHeights.set(pid, { h: box.getBoundingClientRect().height, wasOpen: ow.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                });
                                el.querySelectorAll('.tl-assistant-footer[data-turn-id]').forEach(function(ft){
                                    const tid = ft.getAttribute('data-turn-id');
                                    const box = ft.querySelector(':scope > .tl-files-collapse');
                                    const hdr = ft.querySelector(':scope .tl-files-pill') || ft;
                                    if (tid && box) prevFilesHeights.set(tid, { h: box.getBoundingClientRect().height, wasOpen: ft.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                });
                                el.querySelectorAll('.tl-req-card.expandable[data-request-id]').forEach(function(rc){
                                    const rid = rc.getAttribute('data-request-id');
                                    const box = rc.querySelector(':scope > .tl-req-collapse');
                                    const hdr = rc.querySelector(':scope > .tl-req-toggle') || rc;
                                    if (rid && box) prevReqHeights.set(rid, { h: box.getBoundingClientRect().height, wasOpen: rc.classList.contains('open'), hdrTop: hdr.getBoundingClientRect().top });
                                });
                            } else {
                                el = document.createElement('div');
                                el.className = 'tl-row';
                                el.setAttribute('data-row-key', u.key);
                                rowsByKey.set(u.key, el);
                            }
                            el.setAttribute('data-turn-id', u.turnID);
                            if (u.scrollUUID) el.setAttribute('data-scroll-uuid', u.scrollUUID);
                            else el.removeAttribute('data-scroll-uuid');
                            el.style.paddingTop = (u.topSpacing || 0) + 'px';
                            patchRowHTML(el, u.html, hadRowBefore);
                            const snapThinkReveal = !!(patch.threadChanged || patch.initialPlacement);
                            el.querySelectorAll('.tl-think-body[data-streaming="1"][data-think-key]').forEach(function(b){
                                syncThinkRevealNode(b, snapThinkReveal);
                            });
                            const d1650 = '-' + ((nowPerf % 1650) / 1000).toFixed(3) + 's';
                            const d1800 = '-' + ((nowPerf % 1800) / 1000).toFixed(3) + 's';
                            el.querySelectorAll('.tl-p-tool-well.running .tl-p-tool-title, .tl-p-tool-item.running .tl-p-tool-title, .tl-p-panel.running > .tl-p-hdr .tl-p-summary, .tl-p-shimmer-orange, .tl-tool-row.running .tl-tool-verb, .tl-tool-row.running .tl-tool-obj').forEach(function(n){
                                n.style.animationDelay = d1650;
                            });
                            el.querySelectorAll('.tl-shimmer-text').forEach(function(n){
                                n.style.animationDelay = d1800;
                            });
                            const hasRunBar = !!el.querySelector('.tl-p-running-bar');
                            el.classList.toggle('tl-row-running-bar', hasRunBar);
                            el.querySelectorAll('.tl-tool-well').forEach(function(w){
                                const tr = w.closest('.tl-tool-row');
                                if (tr && tr.classList.contains('open')) {
                                    w.scrollTop = w.scrollHeight;
                                }
                            });
                            el.querySelectorAll('.tl-activity-cluster[data-cluster-id]').forEach(function(c){
                                const cid = c.getAttribute('data-cluster-id');
                                const body = c.querySelector(':scope > .tl-activity-body');
                                const hdr = c.querySelector(':scope > .tl-activity-hdr') || c;
                                const prev = prevClusterHeights.get(cid);
                                const recent = recentCollapseMap.get('cluster:' + cid);
                                const nowOpen = c.classList.contains('open');
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                if (body && prev && (prev.wasOpen !== nowOpen || hasRecent)) {
                                    const keepAnchor = (prev.wasOpen === nowOpen) && activeCollapseSprings.has('cluster:' + cid);
                                    animateCollapseBox(body, nowOpen, prev.h, 'cluster:' + cid, hasRecent && !!recent.isManual, false, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor, isSendAutoCollapse: isSendScrollBottom && !nowOpen && !(hasRecent && !!recent.isManual) });
                                } else if (body && activeCollapseSprings.has('cluster:' + cid)) {
                                    const ex = activeCollapseSprings.get('cluster:' + cid);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        animateCollapseBox(body, nowOpen, ex.curH, 'cluster:' + cid, !!ex.isManual, false, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });
                            function handoffGrowToCollapse(growMap, growPrefix, id, prevH, hdr, fallbackHdrH) {
                                const growPrev = growMap.get(id);
                                if (!growPrev) return prevH;
                                const hdrH = hdr ? hdr.getBoundingClientRect().height : fallbackHdrH;
                                growMap.delete(id);
                                activeCollapseSprings.delete(growPrefix + id);
                                return Math.min(prevH, Math.max(0, growPrev.curH - hdrH));
                            }
                            el.querySelectorAll('.tl-tool-row[data-tool-row-id]').forEach(function(tr){
                                const tid = tr.getAttribute('data-tool-row-id');
                                const box = tr.querySelector(':scope > .tl-tool-collapse');
                                const hdr = tr.querySelector(':scope > .tl-tool-hdr') || tr;
                                const prev = prevToolHeights.get(tid);
                                const recent = recentCollapseMap.get('tool:' + tid);
                                const nowOpen = tr.classList.contains('open');
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                if (box && prev && (prev.wasOpen !== nowOpen || hasRecent)) {
                                    const fromCollapseH = !nowOpen ? handoffGrowToCollapse(prevTextToolSprings, 'grow-trow:', tid, prev.h, hdr, 28) : prev.h;
                                    const keepAnchor = (prev.wasOpen === nowOpen) && activeCollapseSprings.has('tool:' + tid);
                                    animateCollapseBox(box, nowOpen, fromCollapseH, 'tool:' + tid, hasRecent && !!recent.isManual, false, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor, isSendAutoCollapse: isSendScrollBottom && !nowOpen && !(hasRecent && !!recent.isManual) });
                                } else if (box && activeCollapseSprings.has('tool:' + tid)) {
                                    const ex = activeCollapseSprings.get('tool:' + tid);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        animateCollapseBox(box, nowOpen, ex.curH, 'tool:' + tid, !!ex.isManual, false, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });
                            el.querySelectorAll('.tl-prompt-collapse[data-full-prompt]').forEach(function(pb){
                                const pk = pb.getAttribute('data-full-prompt');
                                const hdr = pb.closest('.tl-user-bubble') || pb;
                                const prev = prevPromptHeights.get(pk);
                                const recent = recentCollapseMap.get('prompt:' + pk);
                                const nowOpen = pb.classList.contains('open');
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                if (prev && (prev.wasOpen !== nowOpen || hasRecent)) {
                                    const keepAnchor = (prev.wasOpen === nowOpen) && activeCollapseSprings.has('prompt:' + pk);
                                    animateCollapseBox(pb, nowOpen, prev.h, 'prompt:' + pk, hasRecent && !!recent.isManual, false, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor });
                                } else if (activeCollapseSprings.has('prompt:' + pk)) {
                                    const ex = activeCollapseSprings.get('prompt:' + pk);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        animateCollapseBox(pb, nowOpen, ex.curH, 'prompt:' + pk, !!ex.isManual, false, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });
                            el.querySelectorAll('.tl-p-think-box.live').forEach(function(tb){
                                const th = tb.closest('.tl-p-think');
                                const pid = th ? th.getAttribute('data-panel-think-id') : null;
                                if (th && th.classList.contains('open') && pid) {
                                    const st = thinkBoxChaseMap.get(pid);
                                    if (st) {
                                        st.box = tb;
                                        st.progUntil = Date.now() + 120;
                                        tb.scrollTop = st.pos;
                                    }
                                    syncThinkBoxChase(tb);
                                }
                            });
                            el.querySelectorAll('.tl-p-well-box').forEach(function(wb){
                                const pt = wb.closest('[data-panel-tool-id]');
                                if (pt && pt.classList.contains('running') && pt.classList.contains('open')) {
                                    wb.scrollTop = wb.scrollHeight;
                                }
                            });
                            let foldedExistingPanelThisPatch = false;
                            let extraRemovedFoldH = 0;
                            if (hadRowBefore && canTrackFoldTransition && removedFoldableRunsByTurn.has(u.turnID)) {
                                const keptTargetPanel = el.querySelector(':scope > .tl-p-panel.tl-p-activity:not(.open), :scope > .tl-p-panel.tone-tool[data-panel-activity-id]:not(.open)');
                                if (keptTargetPanel) {
                                    const runs = removedFoldableRunsByTurn.get(u.turnID) || [];
                                    const reservedNewFirstIDs = newFoldFirstIDsByTurn.get(u.turnID);
                                    for (let ri = 0; ri < runs.length; ri++) {
                                        const run = runs[ri];
                                        if (!run.consumed
                                            && run.hostRowKey === u.key
                                            && !(reservedNewFirstIDs && run.firstID && reservedNewFirstIDs.has(run.firstID))
                                            && run.expandedH >= 0.5) {
                                            run.consumed = true;
                                            extraRemovedFoldH += run.expandedH;
                                        }
                                    }
                                }
                            }
                            el.querySelectorAll('.tl-p-panel[data-panel-activity-id]').forEach(function(p){
                                const pid = p.getAttribute('data-panel-activity-id');
                                const box = p.querySelector(':scope > .tl-p-collapse');
                                const hdr = p.querySelector(':scope > .tl-p-hdr') || p;
                                const prev = prevPanelActHeights.get(pid);
                                const recent = recentCollapseMap.get('pact:' + pid);
                                const nowOpen = p.classList.contains('open');
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                let prevOpenThinkH = 0;
                                let prevOpenThinkTop = undefined;
                                prevPanelThinkHeights.forEach(function(ptInfo) {
                                    if (ptInfo && ptInfo.h > prevOpenThinkH) {
                                        prevOpenThinkH = ptInfo.h;
                                        prevOpenThinkTop = ptInfo.hdrTop;
                                    }
                                });
                                if (box && !prev && (prevUncollapsiblePanelH > 0 || prevOpenThinkH >= 4 || extraRemovedFoldH >= 4) && canTrackFoldTransition) {
                                    activeCollapseSprings.delete('grow-row:' + u.key);
                                    prevPanelToolSprings.forEach(function(_, ptid){ activeCollapseSprings.delete('grow-ptool:' + ptid); });
                                    const hdrH = hdr ? hdr.getBoundingClientRect().height : 34;
                                    const baseBodyH = prevUncollapsiblePanelH > 0 ? Math.max(0, prevUncollapsiblePanelH - hdrH) : prevOpenThinkH;
                                    const fromBodyH = baseBodyH + extraRemovedFoldH;
                                    extraRemovedFoldH = 0;
                                    const foldAnchorTop = prevUncollapsiblePanelH > 0 ? prevUncollapsiblePanelTop : prevOpenThinkTop;
                                    if ((!nowOpen && fromBodyH >= 4) || (nowOpen && fromBodyH >= 1)) {
                                        foldedExistingPanelThisPatch = true;
                                        animateCollapseBox(box, nowOpen, fromBodyH, 'pact:' + pid, false, false, { headerEl: hdr, beforeHeaderTop: foldAnchorTop, isSendAutoCollapse: isSendScrollBottom && !nowOpen });
                                    }
                                } else if (box && prev && (prev.wasOpen !== nowOpen || hasRecent || (!nowOpen && extraRemovedFoldH >= 4))) {
                                    const exSpring = activeCollapseSprings.get('pact:' + pid);
                                    const absorbingRemoved = !nowOpen && prev.wasOpen === nowOpen && !hasRecent && extraRemovedFoldH >= 4;
                                    const keepAnchor = (prev.wasOpen === nowOpen) && !!exSpring;
                                    const baseH = exSpring ? exSpring.curH : prev.h;
                                    const fromH = baseH + extraRemovedFoldH;
                                    extraRemovedFoldH = 0;
                                    foldedExistingPanelThisPatch = true;
                                    animateCollapseBox(box, nowOpen, fromH, 'pact:' + pid, !absorbingRemoved && hasRecent && !!recent.isManual, false, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor, isSendAutoCollapse: isSendScrollBottom && !nowOpen && !(!absorbingRemoved && hasRecent && !!recent.isManual) });
                                } else if (box && activeCollapseSprings.has('pact:' + pid)) {
                                    const ex = activeCollapseSprings.get('pact:' + pid);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        foldedExistingPanelThisPatch = true;
                                        animateCollapseBox(box, nowOpen, ex.curH, 'pact:' + pid, !!ex.isManual, false, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });
                            el.querySelectorAll('.tl-p-think[data-panel-think-id]').forEach(function(th){
                                const pid = th.getAttribute('data-panel-think-id');
                                const box = th.querySelector(':scope > .tl-p-think-collapse');
                                const hdr = th.querySelector(':scope > .tl-p-think-pill') || th;
                                const prev = prevPanelThinkHeights.get(pid);
                                const recent = recentCollapseMap.get('pthink:' + pid);
                                const nowOpen = th.classList.contains('open');
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                if (box && prev && (prev.wasOpen !== nowOpen || hasRecent)) {
                                    const keepAnchor = (prev.wasOpen === nowOpen) && activeCollapseSprings.has('pthink:' + pid);
                                    animateCollapseBox(box, nowOpen, prev.h, 'pthink:' + pid, hasRecent && !!recent.isManual, false, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor, isSendAutoCollapse: isSendScrollBottom && !nowOpen && !(hasRecent && !!recent.isManual) });
                                } else if (box && activeCollapseSprings.has('pthink:' + pid)) {
                                    const ex = activeCollapseSprings.get('pthink:' + pid);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        animateCollapseBox(box, nowOpen, ex.curH, 'pthink:' + pid, !!ex.isManual, false, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });
                            el.querySelectorAll('[data-panel-tool-id]').forEach(function(pt){
                                const pid = pt.getAttribute('data-panel-tool-id');
                                const box = pt.querySelector(':scope > .tl-p-tool-collapse');
                                const hdr = pt.querySelector(':scope > .tl-p-tool-hdr') || pt;
                                const prev = prevPanelToolHeights.get(pid);
                                const recent = recentCollapseMap.get('ptool:' + pid);
                                const nowOpen = pt.classList.contains('open');
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                if (box && prev && (prev.wasOpen !== nowOpen || hasRecent)) {
                                    const fromCollapseH = !nowOpen ? handoffGrowToCollapse(prevPanelToolSprings, 'grow-ptool:', pid, prev.h, hdr, 32) : prev.h;
                                    const keepAnchor = (prev.wasOpen === nowOpen) && activeCollapseSprings.has('ptool:' + pid);
                                    animateCollapseBox(box, nowOpen, fromCollapseH, 'ptool:' + pid, hasRecent && !!recent.isManual, false, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor, isSendAutoCollapse: isSendScrollBottom && !nowOpen && !(hasRecent && !!recent.isManual) });
                                } else if (box && !prev && nowOpen && hadRowBefore && prevPanelToolIDs.has(pid) && !prevRowGrow && !prevPanelToolSprings.has(pid) && canAnimateLiveMotion) {
                                    animateCollapseBox(box, true, 0, 'ptool:' + pid, false);
                                } else if (box && activeCollapseSprings.has('ptool:' + pid)) {
                                    const ex = activeCollapseSprings.get('ptool:' + pid);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        animateCollapseBox(box, nowOpen, ex.curH, 'ptool:' + pid, !!ex.isManual, false, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });
                            el.querySelectorAll('.tl-p-output-wrap[data-panel-output-id]').forEach(function(ow){
                                const pid = ow.getAttribute('data-panel-output-id');
                                const box = ow.querySelector(':scope > .tl-p-output-collapse');
                                const hdr = ow.querySelector(':scope > .tl-p-output-toggle') || ow;
                                const prev = prevPanelOutputHeights.get(pid);
                                const recent = recentCollapseMap.get('pout:' + pid);
                                const nowOpen = ow.classList.contains('open');
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                if (box && prev && (prev.wasOpen !== nowOpen || hasRecent)) {
                                    const keepAnchor = (prev.wasOpen === nowOpen) && activeCollapseSprings.has('pout:' + pid);
                                    animateCollapseBox(box, nowOpen, prev.h, 'pout:' + pid, hasRecent && !!recent.isManual, false, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor });
                                } else if (box && activeCollapseSprings.has('pout:' + pid)) {
                                    const ex = activeCollapseSprings.get('pout:' + pid);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        animateCollapseBox(box, nowOpen, ex.curH, 'pout:' + pid, !!ex.isManual, false, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });
                            el.querySelectorAll('.tl-assistant-footer[data-turn-id]').forEach(function(ft){
                                const tid = ft.getAttribute('data-turn-id');
                                const box = ft.querySelector(':scope > .tl-files-collapse');
                                const hdr = ft.querySelector(':scope .tl-files-pill') || ft;
                                const prev = prevFilesHeights.get(tid);
                                const recent = recentCollapseMap.get('files:' + tid);
                                const nowOpen = ft.classList.contains('open');
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                if (box && prev && (prev.wasOpen !== nowOpen || hasRecent)) {
                                    const keepOp = !!(prev.wasOpen && nowOpen && recent && recent.resizeOnly);
                                    const keepAnchor = (prev.wasOpen === nowOpen) && activeCollapseSprings.has('files:' + tid);
                                    animateCollapseBox(box, nowOpen, prev.h, 'files:' + tid, hasRecent && !!recent.isManual, keepOp, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor });
                                } else if (box && activeCollapseSprings.has('files:' + tid)) {
                                    const ex = activeCollapseSprings.get('files:' + tid);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        animateCollapseBox(box, nowOpen, ex.curH, 'files:' + tid, !!ex.isManual, ex.keepOpacity, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });
                            el.querySelectorAll('.tl-req-card.expandable[data-request-id]').forEach(function(rc){
                                const rid = rc.getAttribute('data-request-id');
                                if (!rid) return;
                                const box = rc.querySelector(':scope > .tl-req-collapse');
                                const hdr = rc.querySelector(':scope > .tl-req-toggle') || rc;
                                const prev = prevReqHeights.get(rid);
                                const recent = recentCollapseMap.get('req:' + rid);
                                let nowOpen = rc.classList.contains('open');
                                if (recent && nowPerf < recent.until && recent.open !== nowOpen) {
                                    rc.classList.toggle('open', recent.open);
                                    nowOpen = recent.open;
                                }
                                const hasRecent = !!(recent && nowPerf < recent.until && recent.open === nowOpen);
                                if (box && prev && (prev.wasOpen !== nowOpen || hasRecent)) {
                                    const keepAnchor = (prev.wasOpen === nowOpen) && activeCollapseSprings.has('req:' + rid);
                                    animateCollapseBox(box, nowOpen, prev.h, 'req:' + rid, hasRecent && !!recent.isManual, false, { headerEl: hdr, beforeHeaderTop: prev.hdrTop, preserveExistingAnchor: keepAnchor });
                                } else if (box && activeCollapseSprings.has('req:' + rid)) {
                                    const ex = activeCollapseSprings.get('req:' + rid);
                                    if (ex && !ex.isGrow && ex.open === nowOpen) {
                                        animateCollapseBox(box, nowOpen, ex.curH, 'req:' + rid, !!ex.isManual, false, { headerEl: hdr, beforeHeaderTop: prev ? prev.hdrTop : undefined, preserveExistingAnchor: true });
                                    }
                                }
                            });

                            if (!hadRowBefore) {
                                newlyInsertedRows.push({ el: el, u: u });
                            } else if (!foldedExistingPanelThisPatch) {
                                const growPanel = el.querySelector(':scope > .tl-p-panel.tl-p-tool-panel, :scope > .tl-p-panel.tone-tool, :scope > .tl-subagent-card.standalone, :scope > .tl-subagent-group')
                                    || (function(){
                                        const c = el.querySelector(':scope > .tl-activity-cluster.open');
                                        return (c && c.querySelector('.tl-tool-row')) ? c : null;
                                    })();
                                const subStandaloneNow = el.querySelector(':scope > .tl-subagent-card.standalone');
                                const subGroupNow = el.querySelector(':scope > .tl-subagent-group');
                                const subAnyNow = subGroupNow || subStandaloneNow;
                                if (prevRowGrow && growPanel && !reducedMotion) {
                                    animateGrowElement(growPanel, 'grow-row:' + u.key, {
                                        rowEl: el,
                                        topSpacing: u.topSpacing || 0,
                                        fromH: prevRowGrow.curH,
                                        startVel: prevRowGrow.vel,
                                        keepOpacity: !!prevRowGrow.keepOpacity,
                                        fixedTop: !!prevRowGrow.fixedTop
                                    });
                                } else if (subGroupNow && prevSubagentStandaloneH > 0 && canAnimateLiveMotion) {
                                    animateGrowElement(subGroupNow, 'grow-row:' + u.key, {
                                        rowEl: el,
                                        topSpacing: u.topSpacing || 0,
                                        fromH: (u.topSpacing || 0) + prevSubagentStandaloneH,
                                        startVel: 0,
                                        keepOpacity: true,
                                        fixedTop: true
                                    });
                                } else {
                                    if (prevRowGrow) {
                                        activeCollapseSprings.delete('grow-row:' + u.key);
                                    }
                                    let animatedSubChild = false;
                                    el.querySelectorAll('.tl-subagent-group-list > .tl-subagent-card[data-subagent-id]').forEach(function(sc){
                                        const sid = sc.getAttribute('data-subagent-id');
                                        if (!sid) return;
                                        const prevS = prevSubagentSprings.get(sid);
                                        if (prevS && !reducedMotion) {
                                            animatedSubChild = true;
                                            animateGrowElement(sc, 'grow-sub:' + sid, {
                                                fromH: prevS.curH,
                                                startVel: prevS.vel
                                            });
                                        } else if (canAnimateLiveMotion && !prevSubagentIDs.has(sid)) {
                                            animatedSubChild = true;
                                            animateGrowElement(sc, 'grow-sub:' + sid, {
                                                fromH: 0,
                                                startVel: 0
                                            });
                                        }
                                    });
                                    if (!animatedSubChild && subAnyNow && prevSubagentPanelH > 0 && canAnimateLiveMotion) {
                                        const newSubH = subAnyNow.getBoundingClientRect().height;
                                        if (Math.abs(newSubH - prevSubagentPanelH) >= 2.0) {
                                            animateGrowElement(subAnyNow, 'grow-row:' + u.key, {
                                                rowEl: el,
                                                topSpacing: u.topSpacing || 0,
                                                fromH: (u.topSpacing || 0) + prevSubagentPanelH,
                                                startVel: 0,
                                                keepOpacity: true,
                                                fixedTop: true
                                            });
                                        }
                                    }
                                    el.querySelectorAll('[data-panel-tool-id]').forEach(function(pt){
                                        const pid = pt.getAttribute('data-panel-tool-id');
                                        if (!pid) return;
                                        const isVisibleContainer = !!pt.closest('.tl-p-tool-panel')
                                            || !!(pt.closest('.tl-p-panel') && pt.closest('.tl-p-panel').classList.contains('open'));
                                        if (!isVisibleContainer) return;
                                        const prevSep = pt.previousElementSibling && pt.previousElementSibling.classList.contains('tl-p-row-sep')
                                            ? pt.previousElementSibling
                                            : null;
                                        const prevS = prevPanelToolSprings.get(pid);
                                        if (prevS && !reducedMotion) {
                                            animateGrowElement(pt, 'grow-ptool:' + pid, {
                                                fromH: prevS.curH,
                                                startVel: prevS.vel,
                                                sepEl: prevSep
                                            });
                                        } else if (canAnimateLiveMotion && !prevPanelToolIDs.has(pid)) {
                                            animateGrowElement(pt, 'grow-ptool:' + pid, {
                                                fromH: 0,
                                                startVel: 0,
                                                sepEl: prevSep
                                            });
                                        }
                                    });
                                    el.querySelectorAll('.tl-tool-row[data-tool-row-id]').forEach(function(tr){
                                        const tid = tr.getAttribute('data-tool-row-id');
                                        if (!tid) return;
                                        const cl = tr.closest('.tl-activity-cluster');
                                        if (!cl || !cl.classList.contains('open')) return;
                                        const prevS = prevTextToolSprings.get(tid);
                                        if (prevS && !reducedMotion) {
                                            animateGrowElement(tr, 'grow-trow:' + tid, {
                                                fromH: prevS.curH,
                                                startVel: prevS.vel
                                            });
                                        } else if (canAnimateLiveMotion && !prevTextToolIDs.has(tid)) {
                                            animateGrowElement(tr, 'grow-trow:' + tid, {
                                                fromH: 0,
                                                startVel: 0
                                            });
                                        }
                                    });
                                }
                            }
                        }
                    }

                    if (patch.orderChanged && patch.order) {
                        let cursor = col.firstElementChild;
                        for (const k of patch.order) {
                            const el = rowsByKey.get(k);
                            if (!el) continue;
                            if (el === cursor) {
                                cursor = cursor.nextElementSibling;
                            } else {
                                col.insertBefore(el, cursor);
                            }
                        }
                    }

                    if (newlyInsertedRows.length && canTrackFoldTransition) {
                        for (let i = 0; i < newlyInsertedRows.length; i++) {
                            const item = newlyInsertedRows[i];
                            const newEl = item.el;
                            const newU = item.u;
                            if (!newEl || !newEl.isConnected) continue;
                            const foldPanel = newEl.querySelector(':scope > .tl-p-panel.tl-p-activity:not(.open), :scope > .tl-p-panel.tone-tool[data-panel-activity-id]:not(.open)');
                            if (foldPanel && removedFoldableRunsByTurn.has(newU.turnID)) {
                                const pid = foldPanel.getAttribute('data-panel-activity-id') || '';
                                const runs = removedFoldableRunsByTurn.get(newU.turnID) || [];
                                let pidFirstID = '';
                                if (pid.indexOf('activity-group-') === 0) pidFirstID = pid.slice('activity-group-'.length);
                                else if (pid.indexOf('tool-group-') === 0) pidFirstID = pid.slice('tool-group-'.length);
                                let matchedRun = null;
                                for (let ri = 0; ri < runs.length; ri++) {
                                    if (!runs[ri].consumed && runs[ri].expandedH >= 4 && pidFirstID && runs[ri].firstID === pidFirstID) {
                                        matchedRun = runs[ri];
                                        break;
                                    }
                                }
                                if (!matchedRun) {
                                    for (let ri = 0; ri < runs.length; ri++) {
                                        if (!runs[ri].consumed && runs[ri].expandedH >= 4) {
                                            matchedRun = runs[ri];
                                            break;
                                        }
                                    }
                                }
                                const box = foldPanel.querySelector(':scope > .tl-p-collapse');
                                const hdr = foldPanel.querySelector(':scope > .tl-p-hdr');
                                if (matchedRun && box && pid) {
                                    matchedRun.consumed = true;
                                    animateCollapseBox(box, false, matchedRun.expandedH, 'pact:' + pid, false, false, { headerEl: hdr, beforeHeaderTop: matchedRun.top, isSendAutoCollapse: isSendScrollBottom });
                                    continue;
                                }
                            }
                            if (!canAnimateLiveMotion) continue;
                            const isTailInsert = !hadExistingRowsBeforePatch
                                || (firstExistingOrderIdx >= 0 && (orderIndexMap.get(newU.key) ?? -1) > firstExistingOrderIdx);
                            if (!isTailInsert) continue;
                            if (newEl.classList.contains('tl-row-running-bar')) {
                                const isStagedSendRunBar = !!(newU.turnID && (
                                    pendingUserEntryIDs.has(newU.turnID)
                                    || (!patch.threadChanged && !reducedMotion && isSendScrollBottom && patch.postPatchScroll && patch.postPatchScroll.animated && patch.animateUserEntryIDs && patch.animateUserEntryIDs.indexOf(newU.turnID) >= 0)
                                ));
                                if (isStagedSendRunBar) {
                                    continue;
                                }
                                const runBar = newEl.querySelector(':scope > .tl-p-running-bar');
                                if (runBar) {
                                    animateGrowElement(runBar, 'grow-row:' + newU.key, {
                                        rowEl: newEl,
                                        topSpacing: newU.topSpacing || 0,
                                        fromH: 0,
                                        startVel: 0,
                                        keepOpacity: false
                                    });
                                    continue;
                                }
                            }
                            const growTarget = newEl.querySelector(':scope > .tl-p-panel.tl-p-tool-panel, :scope > .tl-p-panel.tone-tool, :scope > .tl-subagent-card.standalone, :scope > .tl-subagent-group')
                                || (function(){
                                    const c = newEl.querySelector(':scope > .tl-activity-cluster.open');
                                    return (c && c.querySelector('.tl-tool-row')) ? c : null;
                                })();
                            if (growTarget) {
                                if (growTarget.classList.contains('tl-subagent-group') || growTarget.classList.contains('tl-subagent-card')) {
                                    const deferredNodes = growTarget.querySelectorAll('.tl-sub-snippet, .tl-p-sub-snippet');
                                    if (deferredNodes.length) {
                                        for (let d = 0; d < deferredNodes.length; d++) {
                                            deferredNodes[d].style.visibility = 'hidden';
                                        }
                                        setTimeout(function() {
                                            for (let d = 0; d < deferredNodes.length; d++) {
                                                deferredNodes[d].style.visibility = '';
                                            }
                                        }, 140);
                                    }
                                }
                                animateGrowElement(growTarget, 'grow-row:' + newU.key, {
                                    rowEl: newEl,
                                    topSpacing: newU.topSpacing || 0,
                                    fromH: 0,
                                    startVel: 0
                                });
                            }
                        }
                    }

                    reapplyPendingUserBubbleEntries();

                    if (hasScrollClampGuard && Math.abs(collapseFloorH - guardFloorTarget) < 0.25) {
                        const curNatDocHNow = naturalDocumentHeight();
                        const minFloorForScrollY = Math.max(0, (prePatchScrollY + prePatchViewH) - curNatDocHNow);
                        if ((activeCollapseAnchor || prevFloorBeforeGuard > 0.25) && minFloorForScrollY > prevFloorBeforeGuard) {
                            setCollapseFloorHeight(minFloorForScrollY);
                        } else {
                            setCollapseFloorHeight(prevFloorBeforeGuard);
                        }
                    } else if (!activeCollapseAnchor && collapseFloorH > 0.25) {
                        reclaimExcessCollapseFloor();
                    }

                    const postPatchNatDocH = naturalDocumentHeight();
                    const natGrowthAfterPatch = postPatchNatDocH - prePatchNatDocH;
                    if (natGrowthAfterPatch > 0.25 && collapseFloorH > 0.25) {
                        consumeCollapseFloorForGrowth(natGrowthAfterPatch);
                    } else if (natGrowthAfterPatch < -0.25 && collapseFloorH > 0.25 && !activeCollapseAnchor && !isPostScrollBottom) {
                        if ((prePatchScrollY + prePatchViewH) > prePatchNatDocH - 0.5) {
                            const keepFloor = Math.max(collapseFloorH, (prePatchScrollY + prePatchViewH) - postPatchNatDocH);
                            setCollapseFloorHeight(keepFloor);
                        }
                    }

                    deferCollapseAnchorApply = false;
                    releaseCollapseAnchorIfLiveGrowth(prePatchViewH);

                    if (activeCollapseAnchor && !isPostScrollBottom) {
                        const existingSpring = activeCollapseAnchor.springKey
                            ? activeCollapseSprings.get(activeCollapseAnchor.springKey)
                            : null;
                        if (existingSpring && !existingSpring.isGrow) {
                            syncActiveCollapseAnchor(existingSpring, false);
                        } else {
                            syncActiveCollapseAnchor(null, true);
                            activeCollapseAnchor = null;
                        }
                    } else if (shouldAnchorScroll && anchorEl && anchorEl.isConnected) {
                        const anchorAfterTop = anchorEl.getBoundingClientRect().top;
                        const deltaY = anchorAfterTop - anchorBeforeTop;
                        if (Math.abs(deltaY) > 0.5) {
                            const adjustedTop = Math.max(0, (window.scrollY || 0) + deltaY);
                            lastScrollTop = adjustedTop;
                            programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 180);
                            window.scrollTo({ top: adjustedTop, behavior: 'auto' });
                            if (chaseRaf) {
                                chasePos = window.scrollY || adjustedTop;
                            }
                        }
                    }
                    if (!patch.threadChanged && !patch.initialPlacement && ((patch.upserts && patch.upserts.length) || (patch.removals && patch.removals.length) || patch.orderChanged || patch.geometry)) {
                        lastScrollTop = window.scrollY || 0;
                        programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 180);
                    }

                    if (isFullResync && !patch.postPatchScroll) {
                        const maxTopResync = Math.max(0, document.documentElement.scrollHeight - (window.innerHeight || 0));
                        const restoredY = prevResyncNearBottom ? maxTopResync : Math.max(0, Math.min(maxTopResync, prevResyncScrollY));
                        lastScrollTop = restoredY;
                        programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 180);
                        window.scrollTo({ top: restoredY, behavior: 'auto' });
                    }
                    syncRunningBarLayout(prevBarInfo, wasNearBottom, !!(patch.threadChanged || isFullResync || patch.initialPlacement || patch.postPatchScroll));

                    let deferredUserEntryReveal = false;
                    const pendingEntryIDs = (patch.animateUserEntryIDs && patch.animateUserEntryIDs.length && !reducedMotion)
                        ? patch.animateUserEntryIDs.slice()
                        : [];
                    const pendingEntryClass = patch.animateUserEntryClass || 'tl-user-enter-float';
                    if (patch.postPatchScroll) {
                        if (patch.initialPlacement && window.__difCancelSmoothScroll) window.__difCancelSmoothScroll();
                        stopBottomChase();
                        if (patch.postPatchScroll.mode === 'top') {
                            userDetached = true;
                            clearCollapseAnchorForUserScroll();
                            const anim = !!patch.postPatchScroll.animated;
                            programmaticScrollUntil = Date.now() + (anim ? 1200 : 120);
                            if (window.__difSmoothScrollTo) {
                                window.__difSmoothScrollTo(0, anim);
                            } else {
                                window.scrollTo({ top: 0, behavior: anim ? 'smooth' : 'auto' });
                            }
                        } else if (patch.postPatchScroll.mode === 'bottom') {
                            if (isSendScrollBottom) {
                                const animSend = !!patch.postPatchScroll.animated && !reducedMotion;
                                const shouldStageSendEntry = animSend && !patch.threadChanged && pendingEntryIDs.length > 0;
                                let revealSentEntries = null;
                                let revealFallbackTimer = 0;
                                let didReveal = false;
                                if (shouldStageSendEntry) {
                                    deferredUserEntryReveal = true;
                                    for (let hi = 0; hi < pendingEntryIDs.length; hi++) {
                                        holdUserBubbleEntry(pendingEntryIDs[hi]);
                                    }
                                    revealSentEntries = function() {
                                        if (didReveal) return;
                                        didReveal = true;
                                        if (revealFallbackTimer) {
                                            clearTimeout(revealFallbackTimer);
                                            pendingUserEntryFallbackTimers.delete(revealFallbackTimer);
                                            revealFallbackTimer = 0;
                                        }
                                        for (let ri = 0; ri < pendingEntryIDs.length; ri++) {
                                            triggerUserBubbleEntry(pendingEntryIDs[ri], pendingEntryClass);
                                        }
                                    };
                                }
                                const sendOpts = {
                                    fromSend: true,
                                    easing: 'out',
                                    useQuickSendDuration: prePatchDistFromBottom <= 52
                                };
                                if (revealSentEntries) {
                                    sendOpts.onProgress = function(t) {
                                        if (t >= 0.78) revealSentEntries();
                                    };
                                    sendOpts.onDone = revealSentEntries;
                                    sendOpts.onCancel = revealSentEntries;
                                }
                                const scheduledSendDurMs = scrollToBottomImpl(animSend, sendOpts) || 0;
                                if (revealSentEntries && !didReveal) {
                                    const fallbackMs = (scheduledSendDurMs > 0 ? scheduledSendDurMs : 460) + 80;
                                    revealFallbackTimer = setTimeout(revealSentEntries, fallbackMs);
                                    pendingUserEntryFallbackTimers.add(revealFallbackTimer);
                                }
                            } else {
                                scrollToBottomImpl(!!patch.postPatchScroll.animated);
                            }
                        } else if (patch.postPatchScroll.mode === 'turn' && patch.postPatchScroll.targetID) {
                            scrollToTargetImpl(
                                patch.postPatchScroll.targetID,
                                !!patch.postPatchScroll.animated,
                                !!patch.postPatchScroll.center,
                                !!patch.postPatchScroll.flash,
                                patch.postPatchScroll.citation || null
                            );
                        }
                    } else if (patch.initialPlacement) {
                        if (window.__difCancelSmoothScroll) window.__difCancelSmoothScroll();
                        stopBottomChase();
                        const placementGen = ++initialPlacementGen;
                        if (patch.initialPlacement.mode === 'topOffset') {
                            userDetached = true;
                            clearCollapseAnchorForUserScroll();
                            programmaticScrollUntil = Date.now() + 250;
                            window.scrollTo({ top: patch.initialPlacement.offsetY || 0, behavior: 'auto' });
                        } else {
                            scrollToBottomImpl(false);
                            requestAnimationFrame(function() {
                                if (!userDetached && placementGen === initialPlacementGen && !activeCollapseAnchor && collapseFloorH <= 0.25) scrollToBottomImpl(false);
                            });
                            setTimeout(function() {
                                if (!userDetached && placementGen === initialPlacementGen && !activeCollapseAnchor && collapseFloorH <= 0.25) scrollToBottomImpl(false);
                            }, 80);
                        }
                    } else if (wasNearBottom && !userDetached && !activeCollapseAnchor) {
                        const natMaxNow = Math.max(0, naturalDocumentHeight() - (window.innerHeight || 0));
                        const curYNow = window.scrollY || 0;
                        if (collapseFloorH > 0.25 && natMaxNow > curYNow + 0.5) {
                            setCollapseFloorHeight(0);
                        }
                        if (collapseFloorH <= 0.25) {
                            const isGeometryOnlyPatch = !!(patch.geometry && !patch.threadChanged && (!patch.upserts || !patch.upserts.length) && (!patch.removals || !patch.removals.length));
                            if (window.__difIsScrollingToBottom) {
                                if (window.__difRefreshSmoothScrollBottom) window.__difRefreshSmoothScrollBottom();
                            } else if (isGeometryOnlyPatch && spacerAnimState.raf) {
                                // Bottom scroll offset is synchronized frame-by-frame inside `stepSpacerAnim`.
                            } else if (isGeometryOnlyPatch && !chaseRaf) {
                                const maxTop = Math.max(0, document.documentElement.scrollHeight - (window.innerHeight || 0));
                                lastScrollTop = maxTop;
                                programmaticScrollUntil = Math.max(programmaticScrollUntil, Date.now() + 180);
                                window.scrollTo({ top: maxTop, behavior: 'auto' });
                            } else {
                                let shouldSkipCompletionFooterChase = false;
                                const allInsertedAreFooter = newlyInsertedRows.every(function(item) {
                                    return !!(item.el && item.el.querySelector(':scope > .tl-assistant-footer'));
                                });
                                const didTransitionCompletionFooter = (removedRunningBar || newlyInsertedRows.length > 0) && allInsertedAreFooter;
                                if (didTransitionCompletionFooter
                                    && !wasChasingBottom
                                    && activeCollapseSprings.size === 0
                                    && !spacerAnimState.raf
                                    && preLastContentRow) {
                                    const postLastContentRow = findLastNonFooterContentRow();
                                    if (postLastContentRow && postLastContentRow === preLastContentRow) {
                                        const postLastContentBottomDocY = (window.scrollY || 0) + postLastContentRow.getBoundingClientRect().bottom;
                                        if ((postLastContentBottomDocY - preLastContentBottomDocY) <= 1.0) {
                                            const lastChild = col ? col.lastElementChild : null;
                                            const lastFooter = lastChild ? lastChild.querySelector(':scope > .tl-assistant-footer') : null;
                                            if (!lastFooter) {
                                                shouldSkipCompletionFooterChase = true;
                                            } else {
                                                const scrollerInset = (geometryLayoutConfig && geometryLayoutConfig.scrollerBottomInset) ? geometryLayoutConfig.scrollerBottomInset : 0;
                                                const safeClearanceBottom = (window.innerHeight || prePatchViewH) - scrollerInset - 8;
                                                if (lastFooter.getBoundingClientRect().bottom <= safeClearanceBottom) {
                                                    shouldSkipCompletionFooterChase = true;
                                                }
                                            }
                                        }
                                    }
                                }
                                if (!shouldSkipCompletionFooterChase) {
                                    startBottomChase();
                                }
                            }
                        }
                    }
                    if (!deferredUserEntryReveal && pendingEntryIDs.length) {
                        for (let ai = 0; ai < pendingEntryIDs.length; ai++) {
                            triggerUserBubbleEntry(pendingEntryIDs[ai], pendingEntryClass);
                        }
                    }
                    syncThinkRevealEngine(!!(patch.threadChanged || patch.initialPlacement));
                    syncOrbEngine(!!patch.themeCSS);
                    syncRunningTimerEngine();
                    syncActivityTimeTooltipAfterPatch();
                    syncContentClipForPinnedBar();
                    if (isCitationAnnotating) renderCitationHighlightRects();
                    if (activeJumpCiteRange) renderJumpCitationHighlightRects();
                    scheduleMetrics();
                    scheduleSubagentAndMaskWarmup(patch.displayStyle);
                    if (!window.__difIsProgrammaticScrolling && !window.__difIsChasingBottom && window.__difSchedulePrewarm) {
                        window.__difSchedulePrewarm('.tl-row');
                    }
                    if (patchTouchesEarlierBanner(patch) || !(col && col.querySelector('.tl-earlier-banner'))) {
                        resetEarlierBannerLoadingImpl();
                    }
                    return { ok: true };
                    } catch (err) {
                        resetEarlierBannerLoadingImpl();
                        const msg = err && err.stack ? String(err.stack) : String(err);
                        post({ type: 'timelineError', stage: 'applyPatch', message: msg });
                        return { ok: false, error: msg };
                    } finally {
                        deferCollapseAnchorApply = false;
                    }
                },
                resetEarlierBannerLoading: resetEarlierBannerLoadingImpl,
                scrollToBottom: scrollToBottomImpl,
                scrollToTarget: scrollToTargetImpl,
                flashTarget: flashTargetImpl,
                setCitationHighlight: function(active) {
                    isCitationAnnotating = !!active;
                    if (isCitationAnnotating) {
                        const sel = window.getSelection && window.getSelection();
                        if (sel && !sel.isCollapsed && sel.rangeCount) {
                            const r = sel.getRangeAt(0);
                            savedSelectionRange = r.cloneRange();
                            savedSelectionRects = snapshotRangeRects(savedSelectionRange);
                        }
                        renderCitationHighlightRects();
                        if (sel && sel.rangeCount) sel.removeAllRanges();
                    } else {
                        if (citeHlLayer) citeHlLayer.innerHTML = '';
                        savedSelectionRange = null;
                        savedSelectionRects = [];
                    }
                }
            };

            function snapshotRangeRects(range) {
                if (!range || !rootEl) return [];
                const rootRect = rootEl.getBoundingClientRect();
                const out = [];
                function pushRects(rectList) {
                    for (let i = 0; i < rectList.length; i++) {
                        const r = rectList[i];
                        if (r.width <= 0.5 || r.height <= 0.5) continue;
                        out.push({
                            left: r.left - rootRect.left,
                            top: r.top - rootRect.top,
                            width: r.width,
                            height: r.height
                        });
                    }
                }
                if (range.startContainer && range.startContainer.nodeType === Node.TEXT_NODE && range.startContainer === range.endContainer) {
                    pushRects(range.getClientRects());
                    return out;
                }
                const rootNode = range.commonAncestorContainer || rootEl;
                if (rootNode.nodeType === Node.TEXT_NODE) {
                    pushRects(range.getClientRects());
                    return out;
                }
                const walker = document.createTreeWalker(rootNode, NodeFilter.SHOW_TEXT);
                const sub = document.createRange();
                let node;
                while ((node = walker.nextNode())) {
                    if (!range.intersectsNode(node)) continue;
                    const len = node.nodeValue ? node.nodeValue.length : 0;
                    if (!len) continue;
                    const start = (node === range.startContainer) ? Math.min(len, range.startOffset) : 0;
                    const end = (node === range.endContainer) ? Math.min(len, range.endOffset) : len;
                    if (end <= start) continue;
                    sub.setStart(node, start);
                    sub.setEnd(node, end);
                    pushRects(sub.getClientRects());
                }
                if (!out.length) {
                    pushRects(range.getClientRects());
                }
                return out;
            }

            function renderCitationHighlightRects() {
                if (!citeHlLayer) return;
                citeHlLayer.innerHTML = '';
                if (!isCitationAnnotating) return;
                let rects = savedSelectionRects;
                if (savedSelectionRange && savedSelectionRange.commonAncestorContainer && savedSelectionRange.commonAncestorContainer.isConnected) {
                    const fresh = snapshotRangeRects(savedSelectionRange);
                    if (fresh.length) rects = fresh;
                }
                if (!rects || !rects.length) return;
                const frag = document.createDocumentFragment();
                for (let i = 0; i < rects.length; i++) {
                    const r = rects[i];
                    const d = document.createElement('div');
                    d.className = 'dif-cite-hl-rect';
                    d.style.left = r.left.toFixed(1) + 'px';
                    d.style.top = r.top.toFixed(1) + 'px';
                    d.style.width = r.width.toFixed(1) + 'px';
                    d.style.height = r.height.toFixed(1) + 'px';
                    frag.appendChild(d);
                }
                citeHlLayer.appendChild(frag);
            }

            window.addEventListener('resize', function(){
                if (isCitationAnnotating) renderCitationHighlightRects();
                if (activeJumpCiteRange) renderJumpCitationHighlightRects();
            }, { passive: true });

            // Selection change -> Native Floating Pill
            let selTimer = 0;
            function emitSelection() {
                if (isCitationAnnotating) return;
                const sel = window.getSelection();
                if (!sel || sel.isCollapsed || !sel.rangeCount) {
                    savedSelectionRange = null;
                    savedSelectionRects = [];
                    post({ type: 'selection', text: '' });
                    return;
                }
                const text = sel.toString().trim();
                if (!text) {
                    savedSelectionRange = null;
                    savedSelectionRects = [];
                    post({ type: 'selection', text: '' });
                    return;
                }
                const range = sel.getRangeAt(0);
                const rect = range.getBoundingClientRect();
                if (!rect || (rect.width === 0 && rect.height === 0)) {
                    savedSelectionRange = null;
                    savedSelectionRects = [];
                    post({ type: 'selection', text: '' });
                    return;
                }
                const startEl = range.startContainer.nodeType === Node.TEXT_NODE
                    ? range.startContainer.parentElement
                    : range.startContainer;
                const rowEl = startEl && startEl.closest ? startEl.closest('.tl-row') : null;
                const turnID = rowEl ? (rowEl.getAttribute('data-turn-id') || '') : '';
                const scopeEl = (startEl && startEl.closest ? startEl.closest('.tl-md-wrap, .tl-user-text') : null) || rowEl;
                let prefix = '';
                let suffix = '';
                if (scopeEl) {
                    try {
                        if (scopeEl.contains(range.startContainer)) {
                            const br = document.createRange();
                            br.selectNodeContents(scopeEl);
                            br.setEnd(range.startContainer, range.startOffset);
                            prefix = br.toString().replace(/\\s+/g, ' ').trim().slice(-32);
                        }
                        if (scopeEl.contains(range.endContainer)) {
                            const ar = document.createRange();
                            ar.selectNodeContents(scopeEl);
                            ar.setStart(range.endContainer, range.endOffset);
                            suffix = ar.toString().replace(/\\s+/g, ' ').trim().slice(0, 32);
                        }
                    } catch (_) {}
                }
                savedSelectionRange = range.cloneRange();
                savedSelectionRects = snapshotRangeRects(savedSelectionRange);
                post({
                    type: 'selection',
                    text: text,
                    turnID: turnID,
                    prefix: prefix,
                    suffix: suffix,
                    rect: { x: rect.left, y: rect.top, width: rect.width, height: rect.height }
                });
            }
            document.addEventListener('selectionchange', function(){
                clearTimeout(selTimer);
                if (isCitationAnnotating) return;
                const sel = window.getSelection();
                if (!sel || sel.isCollapsed || !sel.rangeCount) {
                    savedSelectionRange = null;
                    savedSelectionRects = [];
                    post({ type: 'selection', text: '' });
                    return;
                }
                selTimer = setTimeout(emitSelection, 45);
            });

            function resolveContextTurnID(target) {
                const el = (target && target.nodeType === Node.TEXT_NODE)
                    ? target.parentElement
                    : (target && typeof target.closest === 'function' ? target : (target && target.parentElement ? target.parentElement : null));
                if (!el || typeof el.closest !== 'function') return null;
                if (el.closest('.tl-user-wrap') || el.closest('.tl-handover') || el.closest('.tl-earlier-banner')) {
                    return null;
                }
                const rowEl = el.closest('.tl-row');
                if (!rowEl) return null;
                if (rowEl.querySelector(':scope > .tl-user-wrap') && !rowEl.querySelector(':scope > :not(.tl-user-wrap):not(.tl-handover)')) {
                    return null;
                }
                const tid = rowEl.getAttribute('data-turn-id') || '';
                return tid ? tid : null;
            }
            function postContextTurn(turnID, e) {
                lastPostedContextTurnID = turnID || null;
                post({
                    type: 'context-turn',
                    turnID: turnID || null,
                    threadID: activeThreadID || null,
                    threadGen: activeThreadGen,
                    ts: Date.now(),
                    clientX: e && typeof e.clientX === 'number' ? e.clientX : null,
                    clientY: e && typeof e.clientY === 'number' ? e.clientY : null
                });
            }
            document.addEventListener('mousedown', function(e){
                if (e.button === 2 || (e.button === 0 && e.ctrlKey)) {
                    postContextTurn(resolveContextTurnID(e.target), e);
                } else if (e.button === 0) {
                    if (lastPostedContextTurnID !== null) {
                        postContextTurn(null, e);
                    }
                }
            }, true);
            document.addEventListener('contextmenu', function(e){
                postContextTurn(resolveContextTurnID(e.target), e);
            }, true);

            // Delegated click handler for all interactive timeline & markdown actions
            document.addEventListener('click', function(e){
                const linkEl = e.target.closest('a[href]');
                if (linkEl) {
                    const href = linkEl.getAttribute('href') || '';
                    if (href && href.charAt(0) !== '#') {
                        e.preventDefault();
                        post({ type: 'openLink', url: href });
                        return;
                    }
                }
                const mdBtn = e.target.closest('button[data-action]');
                if (mdBtn) {
                    if (window.__difHandleMarkdownButtonClick) {
                        window.__difHandleMarkdownButtonClick(mdBtn, post);
                    }
                    const mdAction = mdBtn.getAttribute('data-action');
                    if (mdAction === 'toggle-code-wrap' || mdAction === 'toggle-mermaid-src') {
                        reclaimExcessCollapseFloor();
                        scheduleMetrics();
                    }
                    return;
                }

                const btn = e.target.closest('button[data-tl-action]');
                if (!btn) return;
                const action = btn.getAttribute('data-tl-action');
                const rect = btn.getBoundingClientRect();

                if (action === 'toggle-user-long') {
                    const wrap = btn.closest('.tl-user-bubble');
                    const textEls = wrap ? wrap.querySelectorAll('.tl-user-text') : [];
                    let nowExpanded = false;
                    textEls.forEach(function(t){
                        nowExpanded = !t.classList.toggle('collapsed');
                    });
                    const lbl = btn.querySelector('span:first-child');
                    if (lbl) lbl.textContent = nowExpanded ? btn.getAttribute('data-label-less') : btn.getAttribute('data-label-more');
                    const arr = btn.querySelector('.tl-arrow');
                    if (arr) arr.classList.toggle('open', nowExpanded);
                    post({ type: 'action', action: action, key: btn.getAttribute('data-key'), expanded: nowExpanded });
                    return;
                }
                if (action === 'toggle-full-prompt') {
                    const key = btn.getAttribute('data-key');
                    const box = document.querySelector('.tl-prompt-collapse[data-full-prompt="' + key + '"]');
                    if (box) {
                        const hdr = btn.closest('.tl-user-bubble') || btn;
                        const prevH = box.getBoundingClientRect().height;
                        const nowExpanded = box.classList.toggle('open');
                        recentCollapseMap.set('prompt:' + key, { open: nowExpanded, until: performance.now() + 280, isManual: true });
                        animateCollapseBox(box, nowExpanded, prevH, 'prompt:' + key, true, false, { headerEl: hdr });
                        post({ type: 'action', action: action, key: key, expanded: nowExpanded });
                    }
                    return;
                }
                if (action === 'toggle-activity') {
                    const cluster = btn.closest('.tl-activity-cluster');
                    if (!cluster) return;
                    const cid = cluster.getAttribute('data-cluster-id');
                    const body = cluster.querySelector(':scope > .tl-activity-body');
                    const hdr = cluster.querySelector(':scope > .tl-activity-hdr') || btn;
                    const prevH = body ? body.getBoundingClientRect().height : 0;
                    const isOpen = cluster.classList.toggle('open');
                    recentCollapseMap.set('cluster:' + cid, { open: isOpen, until: performance.now() + 280, isManual: true });
                    cluster.querySelectorAll('.tl-phase-group').forEach(function(g){ g.removeAttribute('hidden'); });
                    cluster.querySelectorAll('.tl-phase-badge').forEach(function(b){ b.classList.remove('selected'); });
                    animateCollapseBox(body, isOpen, prevH, 'cluster:' + cid, true, false, { headerEl: hdr });
                    post({
                        type: 'action',
                        action: 'persist-activity',
                        clusterID: cid,
                        showTimeline: isOpen,
                        userInteracted: true,
                        userCollapsedDuringHold: !isOpen,
                        selectedPhaseIdx: null
                    });
                    scheduleMetrics();
                    return;
                }
                if (action === 'select-phase') {
                    const cluster = btn.closest('.tl-activity-cluster');
                    if (!cluster || cluster.getAttribute('data-is-live') === '1') return;
                    const cid = cluster.getAttribute('data-cluster-id');
                    const idx = parseInt(btn.getAttribute('data-phase-idx') || '0', 10);
                    const wasSelected = btn.classList.contains('selected') && cluster.classList.contains('open');
                    const body = cluster.querySelector(':scope > .tl-activity-body');
                    const hdr = cluster.querySelector(':scope > .tl-activity-hdr') || btn;
                    const prevH = body ? body.getBoundingClientRect().height : 0;
                    cluster.querySelectorAll('.tl-phase-badge').forEach(function(b){ b.classList.remove('selected'); });
                    if (wasSelected) {
                        cluster.classList.remove('open');
                        recentCollapseMap.set('cluster:' + cid, { open: false, until: performance.now() + 280, isManual: true });
                        animateCollapseBox(body, false, prevH, 'cluster:' + cid, true, false, { headerEl: hdr });
                        post({ type: 'action', action: 'persist-activity', clusterID: cid, showTimeline: false, userInteracted: true, selectedPhaseIdx: null });
                    } else {
                        btn.classList.add('selected');
                        cluster.classList.add('open');
                        recentCollapseMap.set('cluster:' + cid, { open: true, until: performance.now() + 280, isManual: true });
                        cluster.querySelectorAll('.tl-phase-group').forEach(function(g){
                            if (parseInt(g.getAttribute('data-phase-idx') || '-1', 10) === idx) g.removeAttribute('hidden');
                            else g.setAttribute('hidden', '');
                        });
                        animateCollapseBox(body, true, prevH, 'cluster:' + cid, true, false, { headerEl: hdr });
                        post({ type: 'action', action: 'persist-activity', clusterID: cid, showTimeline: false, userInteracted: true, selectedPhaseIdx: idx });
                    }
                    scheduleMetrics();
                    return;
                }
                if (action === 'toggle-tool') {
                    const row = btn.closest('.tl-tool-row');
                    if (!row) return;
                    const collapse = row.querySelector(':scope > .tl-tool-collapse');
                    if (!collapse) return;
                    const hdr = row.querySelector(':scope > .tl-tool-hdr') || btn;
                    const rowId = row.getAttribute('data-tool-row-id');
                    const prevH = collapse.getBoundingClientRect().height;
                    const nowOpen = row.classList.toggle('open');
                    recentCollapseMap.set('tool:' + rowId, { open: nowOpen, until: performance.now() + 280, isManual: true });
                    animateCollapseBox(collapse, nowOpen, prevH, 'tool:' + rowId, true, false, { headerEl: hdr });
                    post({
                        type: 'action',
                        action: 'persist-activity',
                        clusterID: row.getAttribute('data-cluster-id'),
                        toolID: row.getAttribute('data-tool-id'),
                        toolOpen: nowOpen
                    });
                    scheduleMetrics();
                    return;
                }
                if (action === 'toggle-panel-activity') {
                    const panel = btn.closest('.tl-p-panel');
                    if (!panel) return;
                    const pid = btn.getAttribute('data-panel-id') || panel.getAttribute('data-panel-activity-id');
                    const collapse = panel.querySelector(':scope > .tl-p-collapse');
                    if (!collapse) return;
                    const hdr = panel.querySelector(':scope > .tl-p-hdr') || btn;
                    const prevH = collapse.getBoundingClientRect().height;
                    const nowOpen = panel.classList.toggle('open');
                    const lbl = panel.classList.contains('tl-p-fold') ? btn.querySelector('.tl-p-summary') : null;
                    if (lbl && btn.hasAttribute('data-label-open')) {
                        lbl.textContent = nowOpen ? btn.getAttribute('data-label-open') : btn.getAttribute('data-label-closed');
                    }
                    recentCollapseMap.set('pact:' + pid, { open: nowOpen, until: performance.now() + 280, isManual: true });
                    animateCollapseBox(collapse, nowOpen, prevH, 'pact:' + pid, true, false, { headerEl: hdr });
                    post({ type: 'action', action: 'toggle-panel-activity', panelID: pid, expanded: nowOpen });
                    scheduleMetrics();
                    return;
                }
                if (action === 'toggle-panel-thinking') {
                    const card = btn.closest('.tl-p-think');
                    if (!card) return;
                    const pid = btn.getAttribute('data-panel-id') || card.getAttribute('data-panel-think-id');
                    const collapse = card.querySelector(':scope > .tl-p-think-collapse');
                    if (!collapse) return;
                    const hdr = card.querySelector(':scope > .tl-p-think-pill') || btn;
                    const prevH = collapse.getBoundingClientRect().height;
                    const nowOpen = card.classList.toggle('open');
                    recentCollapseMap.set('pthink:' + pid, { open: nowOpen, until: performance.now() + 280, isManual: true });
                    animateCollapseBox(collapse, nowOpen, prevH, 'pthink:' + pid, true, false, { headerEl: hdr });
                    post({ type: 'action', action: 'toggle-panel-thinking', panelID: pid, expanded: nowOpen });
                    scheduleMetrics();
                    return;
                }
                if (action === 'toggle-panel-tool') {
                    const row = btn.closest('[data-panel-tool-id]');
                    if (!row) return;
                    const pid = btn.getAttribute('data-panel-id') || row.getAttribute('data-panel-tool-id');
                    const collapse = row.querySelector(':scope > .tl-p-tool-collapse');
                    if (!collapse) return;
                    const hdr = row.querySelector(':scope > .tl-p-tool-hdr') || btn;
                    const prevH = collapse.getBoundingClientRect().height;
                    const nowOpen = row.classList.toggle('open');
                    recentCollapseMap.set('ptool:' + pid, { open: nowOpen, until: performance.now() + 280, isManual: true });
                    animateCollapseBox(collapse, nowOpen, prevH, 'ptool:' + pid, true, false, { headerEl: hdr });
                    post({ type: 'action', action: 'toggle-panel-tool', panelID: pid, expanded: nowOpen });
                    scheduleMetrics();
                    return;
                }
                if (action === 'toggle-panel-tool-output') {
                    const wrap = btn.closest('.tl-p-output-wrap');
                    if (!wrap) return;
                    const pid = btn.getAttribute('data-panel-id') || wrap.getAttribute('data-panel-output-id');
                    const collapse = wrap.querySelector(':scope > .tl-p-output-collapse');
                    if (!collapse) return;
                    const hdr = wrap.querySelector(':scope > .tl-p-output-toggle') || btn;
                    const prevH = collapse.getBoundingClientRect().height;
                    const nowOpen = wrap.classList.toggle('open');
                    const lbl = btn.querySelector('span:first-child');
                    if (lbl && btn.hasAttribute('data-label-open')) {
                        lbl.textContent = nowOpen ? btn.getAttribute('data-label-open') : btn.getAttribute('data-label-closed');
                    }
                    recentCollapseMap.set('pout:' + pid, { open: nowOpen, until: performance.now() + 280, isManual: true });
                    animateCollapseBox(collapse, nowOpen, prevH, 'pout:' + pid, true, false, { headerEl: hdr });
                    post({ type: 'action', action: 'toggle-panel-tool-output', panelID: pid, expanded: nowOpen });
                    scheduleMetrics();
                    return;
                }

                if (action === 'toggle-runtime-request') {
                    const card = btn.closest('.tl-req-card.expandable');
                    if (!card) return;
                    const reqID = btn.getAttribute('data-request-id') || card.getAttribute('data-request-id');
                    if (!reqID) return;
                    const collapse = card.querySelector(':scope > .tl-req-collapse');
                    if (!collapse) return;
                    const hdr = card.querySelector(':scope > .tl-req-toggle') || btn;
                    const prevH = collapse.getBoundingClientRect().height;
                    const nowOpen = card.classList.toggle('open');
                    recentCollapseMap.set('req:' + reqID, { open: nowOpen, until: performance.now() + 280, isManual: true });
                    animateCollapseBox(collapse, nowOpen, prevH, 'req:' + reqID, true, false, { headerEl: hdr });
                    post({ type: 'action', action: 'toggle-runtime-request', requestID: reqID, expanded: nowOpen });
                    scheduleMetrics();
                    return;
                }

                if (action === 'toggle-changed-files') {
                    const footer = btn.closest('.tl-assistant-footer');
                    const collapse = footer ? footer.querySelector(':scope > .tl-files-collapse') : null;
                    const turnID = btn.getAttribute('data-turn-id') || (footer ? footer.getAttribute('data-turn-id') : '');
                    if (footer && collapse && turnID) {
                        const wasNearBottom = !userDetached && (isNearBottomNow() || chaseRaf !== 0 || !!window.__difIsChasingBottom);
                        const hdr = footer.querySelector(':scope .tl-files-pill') || btn;
                        const prevH = collapse.getBoundingClientRect().height;
                        const nowOpen = footer.classList.toggle('open');
                        const arr = btn.querySelector('.tl-arrow');
                        if (arr) arr.classList.toggle('open', nowOpen);
                        recentCollapseMap.set('files:' + turnID, { open: nowOpen, until: performance.now() + 280, isManual: true });
                        animateCollapseBox(collapse, nowOpen, prevH, 'files:' + turnID, true, false, { headerEl: hdr });
                        if (wasNearBottom && nowOpen && collapseFloorH <= 0.25) {
                            startBottomChase();
                        }
                        post({ type: 'action', action: action, turnID: turnID, expanded: nowOpen });
                        scheduleMetrics();
                        return;
                    }
                }
                if (action === 'toggle-skill-preview') {
                    const card = btn.closest('.tl-skill-card');
                    const box = card ? card.querySelector('.tl-skill-preview') : null;
                    if (box) {
                        const nowHidden = !box.hasAttribute('hidden');
                        if (nowHidden) {
                            box.setAttribute('hidden', '');
                        } else {
                            box.removeAttribute('hidden');
                        }
                        const lbl = btn.querySelector('.tl-skill-preview-label');
                        if (lbl) {
                            lbl.textContent = nowHidden
                                ? (btn.getAttribute('data-label-show') || 'Preview SKILL.md')
                                : (btn.getAttribute('data-label-hide') || 'Hide Preview');
                        }
                        scheduleMetrics();
                    }
                    return;
                }
                if (action === 'load-earlier' || action === 'load-all') {
                    if (btn.disabled || btn.classList.contains('is-loading')) return;
                    beginEarlierBannerLoading(btn);
                }
                if (action === 'toggle-changed-files-all') {
                    const footer = btn.closest('.tl-assistant-footer');
                    const turnID = btn.getAttribute('data-turn-id') || (footer ? footer.getAttribute('data-turn-id') : '');
                    if (turnID) {
                        recentCollapseMap.set('files:' + turnID, { open: true, until: performance.now() + 280, isManual: true, resizeOnly: true });
                    }
                }

                const payload = {
                    type: 'action',
                    action: action,
                    x: rect.left,
                    y: rect.bottom + 2,
                    rectTop: rect.top,
                    rectWidth: rect.width,
                    rectHeight: rect.height
                };
                if (btn.hasAttribute('data-turn-id')) payload.turnID = btn.getAttribute('data-turn-id');
                if (btn.hasAttribute('data-att-id')) payload.attID = btn.getAttribute('data-att-id');
                if (btn.hasAttribute('data-idx')) payload.idx = parseInt(btn.getAttribute('data-idx'), 10);
                if (btn.hasAttribute('data-session-id')) payload.sessionID = btn.getAttribute('data-session-id');
                if (btn.hasAttribute('data-subagent-id')) payload.subagentID = btn.getAttribute('data-subagent-id');
                if (btn.hasAttribute('data-path')) payload.path = btn.getAttribute('data-path');
                if (btn.hasAttribute('data-decision')) payload.decision = btn.getAttribute('data-decision');
                const reqCard = btn.closest('.tl-req-card');
                if (reqCard) {
                    payload.turnID = reqCard.getAttribute('data-turn-id');
                    payload.requestID = reqCard.getAttribute('data-request-id');
                }
                post(payload);
            });

            // Retina 3D Dot-Matrix & Particle-Orb Engine (matching native AlmaParticleOrb & AlmaWorkingDotGrid)
            const ORB_START = performance.now();
            let orbTimer = 0;
            let orbRaf = 0;
            const PI2 = Math.PI * 2;
            const GOLDEN = Math.PI * (3 - Math.sqrt(5));
            function hash2D(a, b) {
                const v = Math.sin(a * 12.9898 + b * 78.233) * 43758.5453;
                return v - Math.floor(v);
            }
            function proj3D(yaw, pitch, cx, cy, scale) {
                const sp = Math.sin(pitch), cp = Math.cos(pitch);
                const sy = Math.sin(yaw), cyaw = Math.cos(yaw);
                return function(x, y, z) {
                    const rx = x * cyaw + z * sy;
                    const rz = -x * sy + z * cyaw;
                    const ry = y * cp - rz * sp;
                    const fz = y * sp + rz * cp;
                    return [cx + rx * scale, cy - ry * scale, fz];
                };
            }
            function parseRGB(str) {
                const s = (str || '').trim();
                const li = s.indexOf('('), ri = s.indexOf(')');
                if (s.indexOf('rgb') === 0 && li >= 0 && ri > li) {
                    const p = s.slice(li + 1, ri).split(',');
                    if (p.length >= 3) {
                        const r = parseFloat(p[0]), g = parseFloat(p[1]), b = parseFloat(p[2]);
                        if (Number.isFinite(r) && Number.isFinite(g) && Number.isFinite(b)) return [r, g, b];
                    }
                }
                if (s.length === 7 && s.charAt(0) === '#') {
                    const n = parseInt(s.slice(1), 16);
                    if (!isNaN(n)) return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
                }
                return [223, 225, 229];
            }
            function rgbaStr(rgb, a) {
                return 'rgba(' + Math.round(rgb[0]) + ',' + Math.round(rgb[1]) + ',' + Math.round(rgb[2]) + ',' + Math.max(0.04, Math.min(1, a)).toFixed(3) + ')';
            }
            let cachedOrbTheme = null;
            function resolveOrbTheme() {
                if (cachedOrbTheme) return cachedOrbTheme;
                const cs = getComputedStyle(document.documentElement);
                const rawText = cs.getPropertyValue('--dif-text').trim();
                const resolved = {
                    isDark: (cs.colorScheme || '').indexOf('light') === -1,
                    text: parseRGB(rawText),
                    accent: parseRGB(cs.getPropertyValue('--dif-accent')),
                    orange: parseRGB(cs.getPropertyValue('--dif-orange')),
                    indigo: parseRGB(cs.getPropertyValue('--dif-indigo'))
                };
                if (rawText) cachedOrbTheme = resolved;
                return resolved;
            }
            function drawOrbFrame(canvas, rawT, orbTheme) {
                const size = parseFloat(canvas.getAttribute('data-orb-size') || '17') || 17;
                const mode = canvas.getAttribute('data-orb-mode') || 'rubik';
                const colorKey = canvas.getAttribute('data-orb-color') || 'text';
                const dpr = Math.min(3, window.devicePixelRatio || 2);
                const pxW = Math.round(size * dpr);
                if (canvas.width !== pxW || canvas.height !== pxW) {
                    canvas.width = pxW;
                    canvas.height = pxW;
                }
                const ctx = canvas.getContext('2d');
                if (!ctx) return;
                canvas.setAttribute('data-orb-drawn', '1');
                ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
                ctx.clearRect(0, 0, size, size);
                const rgb = orbTheme[colorKey] || orbTheme.text;
                const isDark = orbTheme.isDark;
                const dots = [];
                const lines = [];
                const cx = size * 0.5, cy = size * 0.5;

                if (mode === 'dotSphere' || mode === 'dotOrbit' || mode === 'dotTriangle') {
                    const count = 18;
                    const scale = size * 0.42;
                    const baseR = Math.max(0.85, size * 0.082);
                    const yaw = rawT * 0.92;
                    const pitch = 0.44 + 0.34 * Math.sin(rawT * 0.62);
                    const sy = Math.sin(yaw), cyaw = Math.cos(yaw);
                    const sp = Math.sin(pitch), cp = Math.cos(pitch);
                    for (let i = 0; i < count; i++) {
                        let px = 0, py = 0, rs = 1, op = 1, pz = 0;
                        if (mode === 'dotSphere') {
                            const fy = 1 - (i / (count - 1)) * 2;
                            const fr = Math.sqrt(Math.max(0, 1 - fy * fy));
                            const th = GOLDEN * i;
                            const sx = Math.cos(th) * fr, sz = Math.sin(th) * fr;
                            const x1 = sx * cyaw + sz * sy;
                            const z1 = -sx * sy + sz * cyaw;
                            const y2 = fy * cp - z1 * sp;
                            const z2 = fy * sp + z1 * cp;
                            const breath = 0.84 + 0.14 * Math.sin(rawT * 2.3 + i * 1.41);
                            const depth = Math.max(0, Math.min(1, (z2 + 1) * 0.5));
                            px = x1 * 0.88 * breath; py = y2 * 0.88 * breath; pz = z2;
                            rs = 0.42 + 0.96 * depth; op = 0.16 + 0.84 * depth;
                        } else if (mode === 'dotOrbit') {
                            const ang = (i / count) * PI2;
                            const wave = 0.5 + 0.5 * Math.cos(ang - rawT * 3.8);
                            const rad = 0.80 + 0.08 * wave;
                            px = Math.cos(ang) * rad; py = Math.sin(ang) * rad;
                            rs = 0.52 + 0.78 * Math.pow(wave, 1.5);
                            op = 0.24 + 0.76 * Math.pow(wave, 1.35);
                        } else {
                            const side = Math.floor(i / 6), step = (i % 6) / 6;
                            const v = [[0, -0.82], [0.71, 0.44], [-0.71, 0.44]];
                            const a = v[side], b = v[(side + 1) % 3];
                            const lx = a[0] + (b[0] - a[0]) * step;
                            const ly = a[1] + (b[1] - a[1]) * step;
                            const spin = 0.72 * rawT;
                            px = lx * Math.cos(spin) - ly * Math.sin(spin);
                            py = lx * Math.sin(spin) + ly * Math.cos(spin);
                            const wave = 0.5 + 0.5 * Math.cos((i / count) * PI2 - rawT * 3.2);
                            rs = 0.55 + 0.7 * wave; op = 0.35 + 0.65 * wave;
                        }
                        dots.push([cx + px * scale, cy + py * scale, pz, baseR * rs, op]);
                    }
                    dots.sort(function(a, b){ return a[2] - b[2]; });
                    for (const d of dots) {
                        ctx.fillStyle = rgbaStr(rgb, d[4]);
                        ctx.beginPath(); ctx.arc(d[0], d[1], d[3], 0, PI2); ctx.fill();
                    }
                    return;
                }

                const rScale = Math.pow(Math.max(1, size) / 300, 0.6);
                if (mode === 'rubik') {
                    const t = rawT * 1.95;
                    const p = proj3D(t * 0.55, 0.35 + 0.1 * Math.sin(t * 0.9), cx, cy, size * 0.41);
                    const moves = 14, stepDur = 0.42, holdDur = 1.2;
                    const period = 2 * moves * stepDur + holdDur;
                    const ph = ((t % period) + period) % period;
                    const amts = new Array(moves).fill(0);
                    let active = -1;
                    if (ph < 2 * moves * stepDur) {
                        const h = Math.min(2 * moves - 1, Math.floor(ph / stepDur));
                        const frac = (ph - h * stepDur) / stepDur;
                        const eased = 1 - Math.pow(1 - Math.min(1, frac / 0.7), 3);
                        if (h < moves) { for (let i = 0; i < h; i++) amts[i] = 1; amts[h] = eased; active = h; }
                        else { const b = 2 * moves - 1 - h; for (let i = 0; i < b; i++) amts[i] = 1; amts[b] = 1 - eased; active = b; }
                    }
                    const latR = 4, lonD = 12;
                    for (let r = 0; r <= latR; r++) {
                        const lat = -Math.PI * 0.5 + (r / latR) * Math.PI;
                        const cl = Math.cos(lat), sl = Math.sin(lat);
                        const lc = Math.max(1, Math.round(Math.abs(cl) * lonD));
                        for (let l = 0; l < lc; l++) {
                            const lon = (l / lc) * PI2;
                            let px = cl * Math.cos(lon), py = sl, pz = cl * Math.sin(lon), hit = false;
                            for (let d = 0; d < moves; d++) {
                                if (amts[d] <= 0) continue;
                                const ax = Math.min(2, Math.floor(hash2D(d, 2.3) * 3));
                                const lo = -1 + 0.5 * Math.min(3, Math.floor(hash2D(d, 5.9) * 4));
                                const coord = ax === 0 ? px : (ax === 1 ? py : pz);
                                if (coord < lo || coord >= lo + 0.5) continue;
                                if (d === active) hit = true;
                                const g = (hash2D(d, 7.7) < 0.5 ? 1 : -1) * Math.PI * 0.5 * amts[d];
                                const cg = Math.cos(g), sg = Math.sin(g);
                                if (ax === 0) { const ny = py * cg - pz * sg; pz = py * sg + pz * cg; py = ny; }
                                else if (ax === 1) { const nx = px * cg + pz * sg; pz = -px * sg + pz * cg; px = nx; }
                                else { const nx = px * cg - py * sg; py = px * sg + py * cg; px = nx; }
                            }
                            const [sx, sy, sz] = p(px, py, pz);
                            const dp = (sz + 1) * 0.5;
                            const rad = Math.max(0.3, (1.14 + 3.23 * dp + (hit ? 0.57 : 0)) * rScale);
                            const sh = 0.62 - 0.54 * dp - (hit ? 0.14 : 0);
                            dots.push([sx, sy, sz, rad, isDark ? (1 - sh * 0.72) : (1 - sh * 0.78)]);
                        }
                    }
                } else if (mode === 'globe') {
                    const t = rawT * 1.95;
                    const p = proj3D(t * 0.5, 0.4 + 0.06 * Math.sin(t * 0.35), cx, cy, size * 0.41);
                    const scan = t * 1.1;
                    const latR = 5, lonD = 13;
                    for (let r = 0; r <= latR; r++) {
                        const lat = -Math.PI * 0.5 + (r / latR) * Math.PI;
                        const cl = Math.cos(lat), sl = Math.sin(lat);
                        const lc = Math.max(1, Math.round(Math.abs(cl) * lonD));
                        for (let l = 0; l < lc; l++) {
                            const lon = (l / lc) * PI2;
                            const [sx, sy, sz] = p(cl * Math.cos(lon), sl, cl * Math.sin(lon));
                            const dp = (sz + 1) * 0.5;
                            const diff = Math.atan2(Math.sin(lon + t * 0.5 - scan), Math.cos(lon + t * 0.5 - scan));
                            const pulse = Math.exp(-(diff * diff) / 0.18) * Math.max(0, sz);
                            const rad = Math.max(0.3, (1.14 + 3.23 * dp + 1.9 * pulse) * rScale);
                            const sh = 0.62 - 0.54 * dp;
                            const a = (0.35 + 0.65 * Math.min(1, pulse)) * (isDark ? (1 - sh * 0.72) : (1 - sh * 0.78));
                            dots.push([sx, sy, sz, rad, a]);
                        }
                    }
                } else if (mode === 'web') {
                    const t = rawT * 6.63;
                    const p = proj3D(t * 0.18, 0.32 + 0.1 * Math.sin(t * 0.4), cx, cy, size * 0.41);
                    const nN = 8, nodes = [];
                    for (let i = 0; i < nN; i++) {
                        const fy = 1 - 2 * (i + 0.5) / nN, fr = Math.sqrt(Math.max(0, 1 - fy * fy)), th = i * GOLDEN;
                        nodes.push([fr * Math.cos(th), fy, fr * Math.sin(th)]);
                    }
                    for (let i = 0; i < nN; i++) {
                        const [x1, y1, z1] = p(nodes[i][0], nodes[i][1], nodes[i][2]);
                        const dp = (z1 + 1) * 0.5;
                        for (let j = i + 1; j < nN; j++) {
                            const dx = nodes[i][0] - nodes[j][0], dy = nodes[i][1] - nodes[j][1], dz = nodes[i][2] - nodes[j][2];
                            if (Math.hypot(dx, dy, dz) < 1.15) {
                                const [x2, y2, z2] = p(nodes[j][0], nodes[j][1], nodes[j][2]);
                                lines.push([x1, y1, x2, y2, 0.25 + 0.45 * ((z1 + z2) * 0.25 + 0.5)]);
                            }
                        }
                        const pulse = 1 + 0.25 * Math.sin(t * 1.4 + i * 2.7);
                        const sh = 0.55 - 0.45 * dp;
                        dots.push([x1, y1, z1, Math.max(0.3, (2.1 + 2.7 * dp) * pulse * rScale), isDark ? (1 - sh * 0.72) : (1 - sh * 0.78)]);
                    }
                } else if (mode === 'orbits') {
                    const t = rawT * 2.4;
                    const radBase = size * 0.41;
                    const p = proj3D(t * 0.12, 0.3, cx, cy, 1);
                    for (let idx = 0; idx < 3; idx++) {
                        const j = hash2D(idx, 1.7), tt = hash2D(idx, 5.2), e = hash2D(idx, 8.9);
                        const or = radBase * (0.45 + 0.52 * j);
                        const phi = j * PI2, theta = Math.acos(2 * tt - 1);
                        const nx = Math.sin(theta) * Math.cos(phi), ny = Math.cos(theta), nz = Math.sin(theta) * Math.sin(phi);
                        let ux = -ny, uy = nx; const uL = Math.max(1e-6, Math.hypot(ux, uy)); ux /= uL; uy /= uL;
                        const vx = -nz * uy, vy = nz * ux, vz = nx * uy - ny * ux;
                        const vel = (0.25 + 0.55 * e) * (e > 0.5 ? 1 : -1);
                        for (let g = 0; g < 10; g++) {
                            const ang = (g / 10) * PI2;
                            const [sx, sy, sz] = p((ux * Math.cos(ang) + vx * Math.sin(ang)) * or, (uy * Math.cos(ang) + vy * Math.sin(ang)) * or, vz * Math.sin(ang) * or);
                            const dp = (sz / Math.max(1e-4, or) + 1) * 0.5;
                            dots.push([sx, sy, sz, Math.max(0.3, 1.2 * rScale), 0.28 * (0.4 + 0.6 * dp)]);
                        }
                        for (let k = 0; k < 3; k++) {
                            const ang = t * vel + (k / 3) * PI2 + tt * 6;
                            const [sx, sy, sz] = p((ux * Math.cos(ang) + vx * Math.sin(ang)) * or, (uy * Math.cos(ang) + vy * Math.sin(ang)) * or, vz * Math.sin(ang) * or);
                            const dp = (sz / Math.max(1e-4, or) + 1) * 0.5;
                            dots.push([sx, sy, sz, Math.max(0.3, (1.8 + 2.4 * dp) * rScale), 0.85]);
                        }
                    }
                } else {
                    // 'morph': circle -> triangle -> square smooth dot perimeter
                    const t = rawT * 2.08;
                    const shapes = [
                        function(u) { const a = -Math.PI * 0.5 + u * PI2; return [Math.cos(a) * 0.34, Math.sin(a) * 0.34]; },
                        function(u) {
                            const v = [[0, -0.37], [0.34, 0.23], [-0.34, 0.23]];
                            const idx = Math.min(2, Math.floor(u * 3)), f = u * 3 - idx;
                            const a = v[idx], b = v[(idx + 1) % 3];
                            return [a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f];
                        },
                        function(u) {
                            const v = [[-0.29, -0.29], [0.29, -0.29], [0.29, 0.29], [-0.29, 0.29]];
                            const idx = Math.min(3, Math.floor(u * 4)), f = u * 4 - idx;
                            const a = v[idx], b = v[(idx + 1) % 4];
                            return [a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f];
                        }
                    ];
                    const hold = 1.4, morphDur = 0.9, cyc = hold + morphDur;
                    const w = ((t % (cyc * 3)) + cyc * 3) % (cyc * 3);
                    const si = Math.min(2, Math.floor(w / cyc));
                    const lt = w - si * cyc;
                    const rm = lt > hold ? (lt - hold) / morphDur : 0;
                    const m = rm * rm * (3 - 2 * rm);
                    const sA = shapes[si], sB = shapes[(si + 1) % 3];
                    const dc = 18;
                    for (let i = 0; i < dc; i++) {
                        const a = sA(i / dc), b = sB(i / dc);
                        dots.push([cx + (a[0] + (b[0] - a[0]) * m) * size, cy + (a[1] + (b[1] - a[1]) * m) * size, 0, Math.max(0.45, size * 0.052), 0.92]);
                    }
                }

                for (const l of lines) {
                    ctx.strokeStyle = rgbaStr(rgb, l[4]);
                    ctx.lineWidth = 0.8;
                    ctx.beginPath(); ctx.moveTo(l[0], l[1]); ctx.lineTo(l[2], l[3]); ctx.stroke();
                }
                dots.sort(function(a, b){ return a[2] - b[2]; });
                for (const d of dots) {
                    ctx.fillStyle = rgbaStr(rgb, d[4]);
                    ctx.beginPath(); ctx.arc(d[0], d[1], d[3], 0, PI2); ctx.fill();
                }
            }

            function paintMissingOrbs(forceAll) {
                const nodes = document.querySelectorAll('canvas.tl-orb-canvas');
                if (!nodes.length) return false;
                let orbTheme = null;
                let rawT = 0;
                nodes.forEach(function(c){
                    if (!forceAll && c.getAttribute('data-orb-drawn') === '1') return;
                    if (!orbTheme) {
                        orbTheme = resolveOrbTheme();
                        rawT = (performance.now() - ORB_START) * 0.001;
                    }
                    drawOrbFrame(c, rawT, orbTheme);
                });
                return true;
            }
            function tickOrbs() {
                orbTimer = 0; orbRaf = 0;
                if (isTimelineSuspended()) return;
                const nodes = document.querySelectorAll('canvas.tl-orb-canvas');
                if (!nodes.length) return;
                if (window.__difIsProgrammaticScrolling) {
                    paintMissingOrbs(false);
                    orbTimer = setTimeout(function(){
                        orbRaf = requestAnimationFrame(tickOrbs);
                    }, 50);
                    return;
                }
                const orbTheme = resolveOrbTheme();
                const rawT = (performance.now() - ORB_START) * 0.001;
                nodes.forEach(function(c){ drawOrbFrame(c, rawT, orbTheme); });
                orbTimer = setTimeout(function(){
                    orbRaf = requestAnimationFrame(tickOrbs);
                }, 34);
            }
            function syncOrbEngine(forcePaint) {
                if (isTimelineSuspended()) {
                    if (orbTimer) { clearTimeout(orbTimer); orbTimer = 0; }
                    if (orbRaf) { cancelAnimationFrame(orbRaf); orbRaf = 0; }
                    return;
                }
                const hasNodes = paintMissingOrbs(!!forcePaint);
                if (!hasNodes) {
                    if (orbTimer) { clearTimeout(orbTimer); orbTimer = 0; }
                    if (orbRaf) { cancelAnimationFrame(orbRaf); orbRaf = 0; }
                    return;
                }
                if (!orbTimer && !orbRaf) {
                    orbRaf = requestAnimationFrame(tickOrbs);
                }
            }
            document.addEventListener('visibilitychange', function(){
                if (isTimelineSuspended()) {
                    if (orbTimer) { clearTimeout(orbTimer); orbTimer = 0; }
                    if (orbRaf) { cancelAnimationFrame(orbRaf); orbRaf = 0; }
                    if (runningTimerInterval) { clearInterval(runningTimerInterval); runningTimerInterval = 0; }
                } else {
                    syncThinkRevealEngine();
                    syncOrbEngine();
                    syncRunningTimerEngine();
                }
            });
            window.addEventListener('focus', function(){ if (!isTimelineSuspended()) syncOrbEngine(); });
            window.addEventListener('pageshow', function(){ if (!isTimelineSuspended()) syncOrbEngine(); });

            // Activity Duration Breakdown Floating Tooltip
            (function initActivityTimeTooltip() {
                const tipEl = document.getElementById('dif-time-tooltip');
                if (!tipEl) return;
                let activeHost = null;

                function makeRow(dotClass, labelText, valueText, pctText) {
                    const row = document.createElement('div');
                    row.className = 'tl-tt-row';
                    const lbl = document.createElement('span');
                    lbl.className = 'tl-tt-label';
                    if (dotClass) {
                        const dot = document.createElement('span');
                        dot.className = 'tl-tt-dot ' + dotClass;
                        lbl.appendChild(dot);
                    }
                    lbl.appendChild(document.createTextNode(labelText || ''));
                    const val = document.createElement('span');
                    val.className = 'tl-tt-val';
                    val.appendChild(document.createTextNode(valueText || ''));
                    if (pctText) {
                        const pct = document.createElement('span');
                        pct.className = 'tl-tt-pct';
                        pct.textContent = pctText;
                        val.appendChild(pct);
                    }
                    row.appendChild(lbl);
                    row.appendChild(val);
                    return row;
                }

                function hideTooltip() {
                    activeHost = null;
                    tipEl.classList.remove('visible', 'below');
                    tipEl.setAttribute('aria-hidden', 'true');
                }

                hideActivityTimeTooltip = hideTooltip;
                syncActivityTimeTooltipAfterPatch = function() {
                    if (activeHost && !activeHost.isConnected) hideTooltip();
                };

                function showTooltipFor(host) {
                    if (!host || !host.isConnected) {
                        hideTooltip();
                        return;
                    }
                    activeHost = host;
                    tipEl.classList.remove('visible', 'below');
                    tipEl.textContent = '';

                    const thinkVal = host.getAttribute('data-tt-think-val');
                    if (thinkVal) {
                        tipEl.appendChild(makeRow(
                            'think',
                            host.getAttribute('data-tt-think-label'),
                            thinkVal,
                            host.getAttribute('data-tt-think-pct')
                        ));
                    }
                    const toolVal = host.getAttribute('data-tt-tool-val');
                    if (toolVal) {
                        tipEl.appendChild(makeRow(
                            'tool',
                            host.getAttribute('data-tt-tool-label'),
                            toolVal,
                            host.getAttribute('data-tt-tool-pct')
                        ));
                    }
                    const div = document.createElement('div');
                    div.className = 'tl-tt-divider';
                    tipEl.appendChild(div);
                    tipEl.appendChild(makeRow(
                        '',
                        host.getAttribute('data-tt-total-label'),
                        host.getAttribute('data-tt-total-val'),
                        ''
                    ));

                    tipEl.style.left = '-9999px';
                    tipEl.style.top = '-9999px';
                    tipEl.setAttribute('aria-hidden', 'false');

                    const hostRect = host.getBoundingClientRect();
                    const tipRect = tipEl.getBoundingClientRect();
                    const gap = 8;
                    const pad = 8;
                    let left = hostRect.right - tipRect.width;
                    if (left < pad) left = pad;
                    if (left + tipRect.width > window.innerWidth - pad) {
                        left = Math.max(pad, window.innerWidth - pad - tipRect.width);
                    }
                    let top = hostRect.top - tipRect.height - gap;
                    let below = false;
                    if (top < pad) {
                        top = hostRect.bottom + gap;
                        below = true;
                    }
                    tipEl.style.left = Math.round(left) + 'px';
                    tipEl.style.top = Math.round(top) + 'px';
                    tipEl.classList.toggle('below', below);
                    tipEl.classList.add('visible');
                }

                document.addEventListener('pointerover', function(e) {
                    const host = e.target && e.target.closest ? e.target.closest('.tl-p-time-host') : null;
                    if (!host || host === activeHost) return;
                    showTooltipFor(host);
                });
                document.addEventListener('pointerout', function(e) {
                    if (!activeHost) return;
                    if (!activeHost.isConnected) {
                        hideTooltip();
                        return;
                    }
                    const toEl = e.relatedTarget;
                    if (toEl && activeHost.contains(toEl)) return;
                    const leavingHost = e.target && e.target.closest ? e.target.closest('.tl-p-time-host') : null;
                    if (leavingHost === activeHost) hideTooltip();
                });
                document.documentElement.addEventListener('pointerleave', hideTooltip);
                document.documentElement.addEventListener('mouseleave', hideTooltip);
                window.addEventListener('scroll', hideTooltip, { passive: true, capture: true });
                window.addEventListener('resize', hideTooltip, { passive: true });
                window.addEventListener('blur', hideTooltip);
                document.addEventListener('click', hideTooltip, true);
            })();

            syncOrbEngine();
            syncRunningTimerEngine();
        })();
        </script>
        </body>
        </html>
        """
    }
}

// MARK: - Activity Summary & Unified Duration Breakdown

struct AlmaActivityDurationBreakdown: Equatable, Sendable {
    private static let maxSafeMs = Int.max / 2

    let thinkingMs: Int
    let toolMs: Int

    init?(thinkingSeconds: TimeInterval, toolDurationMs: Int) {
        let clampedThinkMs: Int
        if thinkingSeconds.isFinite && thinkingSeconds > 0 {
            let scaled = (thinkingSeconds * 1000.0).rounded()
            clampedThinkMs = scaled >= Double(Self.maxSafeMs) ? Self.maxSafeMs : max(0, Int(scaled))
        } else {
            clampedThinkMs = 0
        }
        let clampedToolMs = min(Self.maxSafeMs, max(0, toolDurationMs))
        guard clampedThinkMs + clampedToolMs > 0 else { return nil }
        self.thinkingMs = clampedThinkMs
        self.toolMs = clampedToolMs
    }

    var hasThinking: Bool { thinkingMs > 0 }
    var hasTool: Bool { toolMs > 0 }
    var hasBoth: Bool { hasThinking && hasTool }

    var thinkingText: String { Self.formatUnifiedDuration(ms: thinkingMs) }
    var toolText: String { Self.formatUnifiedDuration(ms: toolMs) }
    var totalText: String { Self.formatUnifiedDuration(ms: thinkingMs + toolMs) }

    private var rawThinkPercent: Double {
        Double(thinkingMs) / Double(thinkingMs + toolMs) * 100.0
    }

    private var percentTexts: (think: String, tool: String) {
        guard hasBoth else {
            return hasThinking ? ("100%", "0%") : ("0%", "100%")
        }
        let rawThink = rawThinkPercent
        if 100.0 - rawThink < 1.0 { return (">99%", "<1%") }
        if rawThink < 1.0 { return ("<1%", ">99%") }
        let roundedThink = min(99, max(1, Int(rawThink.rounded())))
        return ("\(roundedThink)%", "\(100 - roundedThink)%")
    }

    var thinkPercentText: String { percentTexts.think }
    var toolPercentText: String { percentTexts.tool }

    private var barPercents: (think: Double, tool: Double) {
        guard hasBoth else {
            return hasThinking ? (100.0, 0.0) : (0.0, 100.0)
        }
        let minVisual = 4.0
        let rawThink = rawThinkPercent
        if rawThink < minVisual { return (minVisual, 100.0 - minVisual) }
        if 100.0 - rawThink < minVisual { return (100.0 - minVisual, minVisual) }
        return (rawThink, 100.0 - rawThink)
    }

    var thinkBarPercent: Double { barPercents.think }
    var toolBarPercent: Double { barPercents.tool }

    static func formatUnifiedDuration(ms: Int) -> String {
        guard ms > 0 else { return "0s" }
        if ms < 1000 { return "\(ms)ms" }
        if ms < 10_000 {
            let tenths = Int((Double(ms) / 100.0).rounded())
            if tenths >= 100 { return "10s" }
            return tenths % 10 == 0 ? "\(tenths / 10)s" : "\(tenths / 10).\(tenths % 10)s"
        }
        let totalSeconds = Int((Double(ms) / 1000.0).rounded())
        if totalSeconds < 60 { return "\(totalSeconds)s" }
        if totalSeconds < 3600 {
            let mins = totalSeconds / 60
            let rem = totalSeconds % 60
            return rem > 0 ? "\(mins)m \(rem)s" : "\(mins)m"
        }
        let totalMinutes = Int((Double(ms) / 60_000.0).rounded())
        let hours = totalMinutes / 60
        let remMins = totalMinutes % 60
        return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
    }
}

enum AlmaActivitySummaryFormatter {
    private static func text(_ en: String, _ zh: String, isChinese: Bool?) -> String {
        if let isChinese { return isChinese ? zh : en }
        return L(en, zh)
    }

    static func summaryText(
        thinkingCount: Int,
        toolEntries: [AlmaTimelineSegment.ToolCallEntry],
        permissionCount: Int,
        repoRootPath: String?,
        isChinese: Bool? = nil
    ) -> String {
        let toolCount = toolEntries.count
        if thinkingCount == 0 && permissionCount == 0 && toolCount == 1, let single = toolEntries.first {
            return AlmaPathFormatter.shortenPaths(in: single.displayTitle, repoRootPath: repoRootPath)
        }
        let enThought = thinkingCount == 1 ? "1 thought" : "\(thinkingCount) thoughts"
        let enTool = toolCount == 1 ? "1 tool" : "\(toolCount) tools"
        if thinkingCount > 0 && toolCount > 0 && permissionCount == 0 {
            return text("\(enThought) & \(enTool)", "\(thinkingCount) 次思考与 \(toolCount) 个工具", isChinese: isChinese)
        }
        var parts: [String] = []
        if thinkingCount > 0 {
            parts.append(text(enThought, "\(thinkingCount) 次思考", isChinese: isChinese))
        }
        if toolCount > 0 {
            let usePrefix = thinkingCount == 0 && permissionCount == 0
            parts.append(text(usePrefix ? "Used \(enTool)" : enTool, usePrefix ? "用了 \(toolCount) 个工具" : "\(toolCount) 个工具", isChinese: isChinese))
        }
        if permissionCount > 0 {
            let enPerm = permissionCount == 1 ? "1 approval" : "\(permissionCount) approvals"
            parts.append(text(enPerm, "\(permissionCount) 项权限", isChinese: isChinese))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Native Trace Metrics Popover View

private struct AlmaWebTracePopoverView: View {
    let trace: MessageTraceUsage
    let finishedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Message Metrics", "回复指标"))
                .font(.ui(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difText)

            VStack(alignment: .leading, spacing: 5) {
                if let input = trace.inputTokens {
                    row(L("Input tokens", "输入 Token"), formatTokenCount(input))
                }
                if let output = trace.outputTokens {
                    row(L("Output tokens", "输出 Token"), formatTokenCount(output))
                }
                if let reasoning = trace.reasoningTokens, reasoning > 0 {
                    row(L("Reasoning tokens", "思考 Token"), formatTokenCount(reasoning))
                }
                if let cached = trace.cachedInputTokens, cached > 0 {
                    let cacheStr: String = if let rate = trace.cacheHitRate {
                        "\(formatTokenCount(cached)) (\(AlmaMessageTraceFooter.formatCacheHitPercentage(rate)))"
                    } else {
                        formatTokenCount(cached)
                    }
                    row(L("Cache read", "缓存命中"), cacheStr, color: .difAdded)
                }
                if let total = trace.totalTokens {
                    row(L("Total tokens", "总 Token"), formatTokenCount(total))
                }
                if let credits = trace.creditsUsed {
                    row(L("Credits used", "消耗积分"), ProviderUsageParser.formatCredits(credits))
                }
                if let ttft = trace.firstTokenLatencyMs, ttft >= 0 {
                    row(L("TTFT", "首字延迟"), formatLatencySeconds(ttft))
                }
                if let dur = trace.durationMs, dur > 0 {
                    row(L("Duration", "总耗时"), formatDurationMs(dur))
                }
                if let stop = trace.stopReason, !stop.isEmpty {
                    row(L("Stop reason", "结束原因"), stop)
                }
                if let finishedAt {
                    row(L("Finished", "完成时间"), formatClockTime(finishedAt))
                }
            }
        }
        .padding(12)
        .frame(minWidth: 210)
    }

    private func row(_ label: String, _ value: String, color: Color = .difText) -> some View {
        HStack {
            Text(label)
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText2)
            Spacer(minLength: 16)
            Text(value)
                .font(.code(11, weight: .medium))
                .foregroundStyle(color)
        }
    }
}

// MARK: - SwiftUI Representable

struct AlmaWebTimelineRepresentable: NSViewRepresentable {
    let controller: AlmaWebTimelineController
    let thread: AgentThreadRecord?
    let rows: [AlmaWebTimelineRow]
    let geometry: AlmaWebTimelineGeometry
    let colorScheme: ColorScheme
    let typography: MarkdownTypographyStyle
    let liquidGlassEnabled: Bool
    let repoRootPath: String?
    let toolDisclosureMode: Settings.AgentToolDisclosureMode
    let displayStyle: Settings.AgentTimelineDisplayStyle
    var sendAnimationStyle: Settings.AgentSendAnimationStyle = Settings.shared.agentSendAnimationStyle
    let initialPlacement: TimelineInitialScrollPlacement
    let rowStateStore: AlmaTimelineRowStateStore
    let selectionPillHost: AlmaSelectionPillHost
    let snapToBottomToken: Int
    let sendScrollToken: Int
    var recentSentTurnIDs: Set<UUID> = []
    let clearSelectionToken: Int
    var isSlotVisible: Bool = true
    let callbacks: AlmaWebTimelineController.Callbacks

    final class Coordinator {
        weak var controller: AlmaWebTimelineController?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.controller = controller
        sync(controller)
        return controller.containerView
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.controller = controller
        sync(controller)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.controller?.clearForReuseOrDismantle()
        coordinator.controller = nil
    }

    private func sync(_ target: AlmaWebTimelineController) {
        target.callbacks = callbacks
        target.apply(
            thread: thread,
            rows: rows,
            geometry: geometry,
            colorScheme: colorScheme,
            typography: typography,
            liquidGlassEnabled: liquidGlassEnabled,
            repoRootPath: repoRootPath,
            toolDisclosureMode: toolDisclosureMode,
            displayStyle: displayStyle,
            sendAnimationStyle: sendAnimationStyle,
            initialPlacement: initialPlacement,
            rowStateStore: rowStateStore,
            selectionPillHost: selectionPillHost,
            snapToBottomToken: snapToBottomToken,
            sendScrollToken: sendScrollToken,
            recentSentTurnIDs: recentSentTurnIDs,
            clearSelectionToken: clearSelectionToken,
            isSlotVisible: isSlotVisible
        )
    }
}
