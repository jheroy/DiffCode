import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import DifKit

final class TimelineSmoothScrollTests: XCTestCase {
    func testCriticallyDampedPhysicsZeroOvershootAcrossRefreshRates() {
        let target: CGFloat = 320
        for hz in [30.0, 60.0, 120.0] {
            let dt = CGFloat(1.0 / hz)
            var pos: CGFloat = 0
            var vel: CGFloat = 0
            var prevPos: CGFloat = -1
            let maxSteps = Int(hz * 2.0)

            for _ in 0..<maxSteps {
                let next = TimelineScrollPhysics.step(
                    position: pos,
                    velocity: vel,
                    target: target,
                    dt: dt,
                    omega: TimelineScrollPhysics.almaFollowOmega,
                    zeta: 1.0
                )
                XCTAssertGreaterThanOrEqual(next.position, prevPos - 0.0001)
                XCTAssertLessThanOrEqual(next.position, target)
                pos = next.position
                vel = next.velocity
                prevPos = pos
                if next.isSettled { break }
            }
            XCTAssertEqual(pos, target, accuracy: 0.5)
        }

        // Underdamped zeta inputs are clamped to >= 1.0 so chase physics never rebounds past target.
        var pos: CGFloat = 0
        var vel: CGFloat = 0
        for _ in 0..<180 {
            let next = TimelineScrollPhysics.step(
                position: pos,
                velocity: vel,
                target: target,
                dt: 1.0 / 60.0,
                omega: TimelineScrollPhysics.almaFollowOmega,
                zeta: 0.5
            )
            XCTAssertLessThanOrEqual(next.position, target)
            pos = next.position
            vel = next.velocity
            if next.isSettled { break }
        }
        XCTAssertEqual(pos, target, accuracy: 0.5)
    }

    func testFullScreenAndUnderFullFooterPinningPolicy() {
        XCTAssertFalse(AgentTimelineScrollView.hasContentFilledViewport(contentHeight: 320, viewportHeight: 600))
        XCTAssertTrue(AgentTimelineScrollView.hasContentFilledViewport(contentHeight: 598.5, viewportHeight: 600))
        XCTAssertTrue(AgentTimelineScrollView.hasContentFilledViewport(contentHeight: 820, viewportHeight: 600))

        let activeTurnNoTrace = AgentTurnRecord(
            userMessage: "hi",
            assistantMarkdown: "streaming...",
            trace: nil,
            status: .running
        )
        let activeTurnWithTrace = AgentTurnRecord(
            userMessage: "hi",
            assistantMarkdown: "streaming...",
            trace: MessageTraceUsage(inputTokens: 12, outputTokens: 20),
            status: .running
        )
        let completedTurn = AgentTurnRecord(
            userMessage: "hi",
            assistantMarkdown: "done",
            trace: MessageTraceUsage(inputTokens: 12, outputTokens: 20),
            status: .completed
        )

        // Under-full with trace: inline footer grows downward smoothly without overlay pin.
        let underFullDecision = AgentTimelineScrollView.resolveFooterPinningDecision(
            isSlotVisible: true,
            isThreadRunning: true,
            lastTurn: activeTurnWithTrace,
            isNearBottom: true,
            isUserDetachedFromBottom: false,
            hasContentReachedBottom: false
        )
        XCTAssertNil(underFullDecision.pinnedTurnID)
        XCTAssertFalse(underFullDecision.hasPinnedOverlayActive)
        XCTAssertFalse(underFullDecision.isContinuousBottomPinEnabled)
        XCTAssertTrue(underFullDecision.isAutoChaseBottomOnResizeEnabled)

        // Full-screen while trace is still nil: keep continuous bottom pin armed so inline bottom never lags.
        let fullNoTraceDecision = AgentTimelineScrollView.resolveFooterPinningDecision(
            isSlotVisible: true,
            isThreadRunning: true,
            lastTurn: activeTurnNoTrace,
            isNearBottom: true,
            isUserDetachedFromBottom: false,
            hasContentReachedBottom: true
        )
        XCTAssertNil(fullNoTraceDecision.pinnedTurnID)
        XCTAssertFalse(fullNoTraceDecision.hasPinnedOverlayActive)
        XCTAssertTrue(fullNoTraceDecision.isContinuousBottomPinEnabled)
        XCTAssertFalse(fullNoTraceDecision.isAutoChaseBottomOnResizeEnabled)

        // Full-screen with active trace and auto-follow: overlay footer pinned & continuous bottom lock enabled.
        let fullPinnedDecision = AgentTimelineScrollView.resolveFooterPinningDecision(
            isSlotVisible: true,
            isThreadRunning: true,
            lastTurn: activeTurnWithTrace,
            isNearBottom: true,
            isUserDetachedFromBottom: false,
            hasContentReachedBottom: true
        )
        XCTAssertEqual(fullPinnedDecision.pinnedTurnID, activeTurnWithTrace.id)
        XCTAssertTrue(fullPinnedDecision.hasPinnedOverlayActive)
        XCTAssertTrue(fullPinnedDecision.isContinuousBottomPinEnabled)
        XCTAssertFalse(fullPinnedDecision.isAutoChaseBottomOnResizeEnabled)

        // Detached user: never pin or auto-follow.
        let detachedDecision = AgentTimelineScrollView.resolveFooterPinningDecision(
            isSlotVisible: true,
            isThreadRunning: true,
            lastTurn: activeTurnWithTrace,
            isNearBottom: true,
            isUserDetachedFromBottom: true,
            hasContentReachedBottom: true
        )
        XCTAssertNil(detachedDecision.pinnedTurnID)
        XCTAssertFalse(detachedDecision.isContinuousBottomPinEnabled)
        XCTAssertFalse(detachedDecision.isAutoChaseBottomOnResizeEnabled)

        // Completed turn: overlay unpins cleanly.
        let completedDecision = AgentTimelineScrollView.resolveFooterPinningDecision(
            isSlotVisible: true,
            isThreadRunning: false,
            lastTurn: completedTurn,
            isNearBottom: true,
            isUserDetachedFromBottom: false,
            hasContentReachedBottom: true
        )
        XCTAssertNil(completedDecision.pinnedTurnID)
        XCTAssertFalse(completedDecision.hasPinnedOverlayActive)
        XCTAssertFalse(completedDecision.isContinuousBottomPinEnabled)
    }

    func testDocumentResizeScrollActionCollapseAndGrowth() {
        // Under-full growth stays clamped at top and expands downward.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: false,
                crossedFullThreshold: false,
                docHeightDelta: 24,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: true,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false
            ),
            .clampIfOvershot
        )

        // Crossing full-screen boundary without pinned overlay snaps once to activate the pinned footer immediately.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: true,
                docHeightDelta: 48,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false
            ),
            .pinToBottomImmediately
        )

        // Full-screen with pinned overlay glides smoothly upward on both single-line and multi-line growth.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: 120,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: true,
                isChaseTimerActive: false
            ),
            .chaseBottomCriticallyDamped
        )

        // Full-screen streaming growth before trace arrives also glides smoothly upward (no inline footer rendered yet).
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: 80,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false
            ),
            .chaseBottomCriticallyDamped
        )

        // Collapsing while following bottom tracks the shrinking edge synchronously without spring bounce.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: -64,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: true,
                isChaseTimerActive: true
            ),
            .pinToBottomImmediately
        )

        // Collapsing while detached clamps overshot bounds without re-attaching.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: true,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: -120,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false
            ),
            .clampIfOvershot
        )

        // Detached while dragging knob never fights user input.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: true,
                isDraggingScrollerKnob: true,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: -120,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false
            ),
            .none
        )

        // Bounds clamping after shrinkage removes blank void cleanly.
        let clamped = AgentTimelineScrollView.clampedOriginYIfOvershot(
            currentOriginY: 900,
            documentBounds: CGRect(x: 0, y: 0, width: 600, height: 1_100),
            viewportHeight: 600,
            isFlipped: true
        )
        XCTAssertEqual(clamped, 500)
    }

    func testUseLazyMarkdownLayoutStabilityAndStreamingCardReveal() {
        XCTAssertFalse(AlmaStreamingCardReveal<EmptyView>.usesLiveHeightLockingSpring)

        XCTAssertFalse(
            AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
                markdownByteCount: 6_000,
                isTurnActive: true,
                isSegmentStreaming: true,
                isRecentTurnForStableLayout: true
            )
        )
        XCTAssertFalse(
            AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
                markdownByteCount: 6_000,
                isTurnActive: true,
                isSegmentStreaming: false,
                isRecentTurnForStableLayout: false
            )
        )
        // Right after turn completion, recent turns stay eager to avoid tearing down and rebuilding Markdown VStacks.
        XCTAssertFalse(
            AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
                markdownByteCount: 6_000,
                isTurnActive: false,
                isSegmentStreaming: false,
                isRecentTurnForStableLayout: true
            )
        )
        // Older historical turns with large markdown still use lazy layout.
        XCTAssertTrue(
            AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
                markdownByteCount: 6_000,
                isTurnActive: false,
                isSegmentStreaming: false,
                isRecentTurnForStableLayout: false
            )
        )
        XCTAssertFalse(
            AlmaThreadTurnView.shouldUseLazyMarkdownLayout(
                markdownByteCount: 1_200,
                isTurnActive: false,
                isSegmentStreaming: false,
                isRecentTurnForStableLayout: false
            )
        )
    }

    func testSingleLineStreamingGrowthGlidesSmoothlyUpward() {
        // Every newly wrapped streaming line (~18pt) on a full-screen timeline must animate upward
        // with the critically damped spring instead of snapping abruptly line-by-line.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: 18,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: true,
                isChaseTimerActive: false
            ),
            .chaseBottomCriticallyDamped
        )
        // Larger bursts also glide smoothly with the same critically damped spring.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: 64,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: true,
                isChaseTimerActive: true
            ),
            .chaseBottomCriticallyDamped
        )
    }

    func testFixedDurationAsymmetricEaseInOutCurveAndSpeedScaling() {
        // Duration stays strictly fixed for any long scroll distance (so middle speed scales with distance).
        let d500 = TimelineScrollPhysics.easedScrollDuration(forDistance: 500)
        let d5000 = TimelineScrollPhysics.easedScrollDuration(forDistance: 5_000)
        let d30000 = TimelineScrollPhysics.easedScrollDuration(forDistance: 30_000)
        XCTAssertEqual(d500, TimelineScrollPhysics.fixedLongScrollDuration, accuracy: 0.0001)
        XCTAssertEqual(d5000, TimelineScrollPhysics.fixedLongScrollDuration, accuracy: 0.0001)
        XCTAssertEqual(d30000, TimelineScrollPhysics.fixedLongScrollDuration, accuracy: 0.0001)

        // Short jumps (< 180pt) smoothly trim duration down to minShortScrollDuration.
        let dShort = TimelineScrollPhysics.easedScrollDuration(forDistance: 40)
        XCTAssertGreaterThanOrEqual(dShort, TimelineScrollPhysics.minShortScrollDuration)
        XCTAssertLessThan(dShort, TimelineScrollPhysics.fixedLongScrollDuration)

        // Curve boundaries, strict monotonicity, zero overshoot, and faster middle than start/end.
        XCTAssertEqual(TimelineScrollPhysics.asymmetricEaseInOut(0), 0, accuracy: 0.0001)
        XCTAssertEqual(TimelineScrollPhysics.asymmetricEaseInOut(1), 1, accuracy: 0.0001)
        var prev: CGFloat = 0
        for step in 1...100 {
            let u = CGFloat(step) / 100.0
            let val = TimelineScrollPhysics.asymmetricEaseInOut(u)
            XCTAssertGreaterThanOrEqual(val, prev - 0.00001)
            XCTAssertLessThanOrEqual(val, 1.00001)
            prev = val
        }
        let startSlope = TimelineScrollPhysics.asymmetricEaseInOut(0.05) - TimelineScrollPhysics.asymmetricEaseInOut(0.0)
        let midSlope = TimelineScrollPhysics.asymmetricEaseInOut(0.38) - TimelineScrollPhysics.asymmetricEaseInOut(0.33)
        let endSlope = TimelineScrollPhysics.asymmetricEaseInOut(1.0) - TimelineScrollPhysics.asymmetricEaseInOut(0.95)
        XCTAssertGreaterThan(midSlope, startSlope * 3.0)
        XCTAssertGreaterThan(midSlope, endSlope * 3.0)
    }

    func testActiveToolPanelAndFoldedActivityGroupShareStableTransitionID() {
        let tool1ID = UUID()
        let tool2ID = UUID()
        let activeItems: [AgentTurnItem] = [
            AgentTurnItem(id: tool1ID, kind: .toolCall(id: "c1", title: "read A", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(id: tool2ID, kind: .toolCall(id: "c2", title: "read B", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
        ]
        let preReplySegments = AlmaTimelineSegment.group(activeItems, isTurnActive: true, hasAssistantMarkdownFallback: false)
        let preReplyBlocks = AlmaTimelineSegment.coalesceVisibleBlocks(from: preReplySegments)
        XCTAssertEqual(preReplyBlocks.count, 1)

        var withReplyItems = activeItems
        withReplyItems.append(AgentTurnItem(kind: .markdown(text: "Hello")))
        let foldedSegments = AlmaTimelineSegment.group(withReplyItems, isTurnActive: true, hasAssistantMarkdownFallback: false)
        let foldedBlocks = AlmaTimelineSegment.coalesceVisibleBlocks(from: foldedSegments)
        XCTAssertEqual(foldedBlocks.count, 2)

        // Same leading item -> identical stableTransitionID so SwiftUI collapses height smoothly in place.
        XCTAssertEqual(preReplyBlocks[0].stableTransitionID, foldedBlocks[0].stableTransitionID)
    }

    @MainActor
    func testWebTimelineResolveNewUserEntryTurnIDsDeduplicatesAndDefersUnmounted() {
        let mountedID = UUID()
        let unmountedID = UUID()
        let alreadyAnimatedID = UUID()

        let firstBatch = AlmaWebTimelineController.resolveNewUserEntryTurnIDs(
            recentSentTurnIDs: [mountedID, unmountedID, alreadyAnimatedID],
            renderedTargetIDs: [mountedID, alreadyAnimatedID],
            alreadyAnimated: [alreadyAnimatedID]
        )
        XCTAssertEqual(firstBatch, [mountedID])

        // Once `unmountedID` appears in the next patch, it is emitted while `mountedID` is not replayed.
        let secondBatch = AlmaWebTimelineController.resolveNewUserEntryTurnIDs(
            recentSentTurnIDs: [mountedID, unmountedID, alreadyAnimatedID],
            renderedTargetIDs: [mountedID, unmountedID, alreadyAnimatedID],
            alreadyAnimated: [alreadyAnimatedID, mountedID]
        )
        XCTAssertEqual(secondBatch, [unmountedID])
    }

    func testLongUserBubbleCollapsePolicyAtFiveLines() {
        XCTAssertFalse(AlmaUserBubbleLayoutPolicy.shouldCollapseLongText("短消息一行", maxBubbleWidth: 480))
        XCTAssertFalse(AlmaUserBubbleLayoutPolicy.shouldCollapseLongText("1\n2\n3\n4\n5", maxBubbleWidth: 480))
        XCTAssertTrue(AlmaUserBubbleLayoutPolicy.shouldCollapseLongText("1\n2\n3\n4\n5\n6", maxBubbleWidth: 480))
        let longSingleParagraph = String(repeating: "这是一段非常长的发送文本用于验证自动折行超过五行的折叠规则。", count: 15)
        XCTAssertTrue(AlmaUserBubbleLayoutPolicy.shouldCollapseLongText(longSingleParagraph, maxBubbleWidth: 480))
    }

    func testUserBubbleCollapsedLineLimitHonorsExpansion() {
        let longText = String(repeating: "这是一段很长的发送文本，用来确认气泡默认只显示五行。", count: 12)
        XCTAssertEqual(
            AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
                for: longText,
                maxBubbleWidth: 480,
                fontSize: 13,
                isExpanded: false
            ),
            AlmaUserBubbleLayoutPolicy.collapsedMaxLines
        )
        XCTAssertNil(
            AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
                for: longText,
                maxBubbleWidth: 480,
                fontSize: 13,
                isExpanded: true
            )
        )
        XCTAssertNil(
            AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
                for: "短消息一行",
                maxBubbleWidth: 480,
                fontSize: 13,
                isExpanded: false
            )
        )
        XCTAssertNil(
            AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
                for: "",
                maxBubbleWidth: 480,
                fontSize: 13,
                isExpanded: false
            )
        )
    }

    func testSessionReferenceTokenDoesNotInflateBubbleLineEstimate() {
        let reference = SessionReference(id: UUID(), title: "会话发送气泡展开功能失效")
        let token = SessionReferenceCodec.encodeToken(reference)
        let oneLiner = token + "测试一下会话粘贴发送效果。"

        let measured = AlmaUserBubbleLayoutPolicy.displayMeasurementText(for: oneLiner)
        XCTAssertFalse(measured.contains(SessionReferenceCodec.tokenPrefix))
        XCTAssertTrue(measured.contains("会话发送气泡展开功能失效"))
        XCTAssertNil(
            AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
                for: oneLiner,
                maxBubbleWidth: 640,
                fontSize: 13,
                isExpanded: false
            )
        )

        let longBody = token + String(repeating: "后面这段是真正的长内容，应当按显示内容折叠。", count: 20)
        XCTAssertEqual(
            AlmaUserBubbleLayoutPolicy.collapsedLineLimit(
                for: longBody,
                maxBubbleWidth: 640,
                fontSize: 13,
                isExpanded: false
            ),
            AlmaUserBubbleLayoutPolicy.collapsedMaxLines
        )

        let veryLongTitle = SessionReference(id: UUID(), title: String(repeating: "很长很长的会话标题", count: 12))
        let projectedTitle = AlmaUserBubbleLayoutPolicy.displayMeasurementText(
            for: SessionReferenceCodec.encodeToken(veryLongTitle)
        )
        XCTAssertLessThanOrEqual(projectedTitle.count, AlmaUserBubbleLayoutPolicy.pillLabelCharacterBudget)
    }

    func testTimelineJumpPlanNearFarAndReduceMotion() {
        // Near/medium distance stays on directGlide without teleporting.
        let nearPlan = AgentTimelineScrollView.resolveTimelineJumpPlan(
            currentOffsetY: 2_000,
            estimatedTargetOffsetY: 2_650,
            exactMountedTargetOffsetY: 2_640,
            viewportHeight: 700,
            maxOffsetY: 12_000,
            reduceMotion: false
        )
        XCTAssertEqual(nearPlan.mode, .directGlide)
        XCTAssertNil(nearPlan.prepositionOffsetY)
        XCTAssertEqual(nearPlan.initialTargetOffsetY, 2_640, accuracy: 0.5)

        // Far jump upward and downward pre-positions within one lead glide span (~1.45 viewports) so real
        // content glides at manual-flick speed without skipping or cold-mounting 30 intermediate screens.
        let farUpPlan = AgentTimelineScrollView.resolveTimelineJumpPlan(
            currentOffsetY: 11_000,
            estimatedTargetOffsetY: 400,
            exactMountedTargetOffsetY: nil,
            viewportHeight: 700,
            maxOffsetY: 12_000,
            reduceMotion: false
        )
        XCTAssertEqual(farUpPlan.mode, .prepositionThenGlide)
        XCTAssertEqual(farUpPlan.prepositionOffsetY ?? -1, 400 + farUpPlan.leadDistance, accuracy: 0.5)
        XCTAssertEqual(farUpPlan.initialTargetOffsetY, 400, accuracy: 0.5)

        let farDownPlan = AgentTimelineScrollView.resolveTimelineJumpPlan(
            currentOffsetY: 100,
            estimatedTargetOffsetY: 10_500,
            exactMountedTargetOffsetY: nil,
            viewportHeight: 700,
            maxOffsetY: 12_000,
            reduceMotion: false
        )
        XCTAssertEqual(farDownPlan.mode, .prepositionThenGlide)
        XCTAssertEqual(farDownPlan.prepositionOffsetY ?? -1, 10_500 - farDownPlan.leadDistance, accuracy: 0.5)
        XCTAssertEqual(farDownPlan.initialTargetOffsetY, 10_500, accuracy: 0.5)

        // Accessibility Reduce Motion snaps immediately with zero glide.
        let reduceMotionPlan = AgentTimelineScrollView.resolveTimelineJumpPlan(
            currentOffsetY: 100,
            estimatedTargetOffsetY: 8_000,
            exactMountedTargetOffsetY: nil,
            viewportHeight: 700,
            maxOffsetY: 12_000,
            reduceMotion: true
        )
        XCTAssertEqual(reduceMotionPlan.mode, .immediateSnap)
        XCTAssertNil(reduceMotionPlan.prepositionOffsetY)
    }

    func testFlatModeEstimatedRenderHeightCollapsesActivityClusters() {
        var items: [AgentTurnItem] = [
            AgentTurnItem(kind: .thinking(text: "Thinking step 1", durationSeconds: 2.0, segmentKey: nil))
        ]
        for idx in 0..<24 {
            items.append(AgentTurnItem(kind: .toolCall(
                id: "call-\(idx)",
                title: "Read file \(idx)",
                kind: "read",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 10
            )))
        }
        items.append(AgentTurnItem(kind: .markdown(text: "Done.")))

        let turn = AgentTurnRecord(
            userMessage: "Check all files",
            items: items,
            status: .completed
        )
        let flatHeight = AgentTimelineScrollView.estimatedRenderHeight(for: turn, isFlatAlmaMode: true)
        let legacyHeight = AgentTimelineScrollView.estimatedRenderHeight(for: turn, isFlatAlmaMode: false)
        XCTAssertLessThan(flatHeight, 320)
        XCTAssertGreaterThan(legacyHeight, 900)
    }

    @MainActor
    func testTimelineDampedScrollerPrepositionThenFixedGlideConvergesMonotonically() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 600, height: 12_000))
        scrollView.documentView = docView
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let scroller = TimelineDampedScroller()
        scroller.attach(to: scrollView)
        _ = scroller.scrollToTopOffsetY(10_200)

        let plan = AgentTimelineScrollView.resolveTimelineJumpPlan(
            currentOffsetY: 10_200,
            estimatedTargetOffsetY: 1_200,
            exactMountedTargetOffsetY: nil,
            viewportHeight: 600,
            maxOffsetY: 11_400,
            reduceMotion: false
        )
        XCTAssertEqual(plan.mode, .prepositionThenGlide)
        XCTAssertEqual(plan.prepositionOffsetY ?? -1, 1_200 + plan.leadDistance, accuracy: 0.5)

        let jumpGen = scroller.beginProgrammaticTimelineJump()
        XCTAssertEqual(scroller.currentTopOffsetY() ?? -1, 10_200, accuracy: 0.5)

        var sampledOffsets: [CGFloat] = []
        scroller.onScrollMetricsChanged = { metrics in
            sampledOffsets.append(metrics.contentOffsetY)
        }

        var settled = false
        let started = scroller.scrollToTopOffsetEased(
            1_200,
            duration: 0.16,
            programmaticGeneration: jumpGen,
            liveOffsetProvider: nil,
            onSettled: { settled = true }
        )
        XCTAssertNotNil(started)

        let deadline = Date(timeIntervalSinceNow: 1.0)
        while !settled && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(settled)
        XCTAssertTrue(scroller.isProgrammaticTimelineJumpValid(jumpGen))
        XCTAssertEqual(scroller.currentTopOffsetY() ?? -1, 1_200, accuracy: 1.0)
        // Intermediate frames do not spam metrics during programmatic jump; metrics emit once on settle.
        XCTAssertEqual(sampledOffsets.count, 1)
        XCTAssertEqual(sampledOffsets.last ?? -1, 1_200, accuracy: 1.0)

        scroller.finishProgrammaticTimelineJump(generation: jumpGen)
        XCTAssertFalse(scroller.isProgrammaticJumpInFlight)
        scroller.detach()
        window.close()
    }

    func testClipBoundsFollowActionDetachesOnUpwardScrollAndNeverAutoReattachesOnShrink() {
        // Small upward user scroll (even 5pt) detaches immediately.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveClipBoundsFollowAction(
                isProgrammaticAdjustment: false,
                isApplyingProgrammaticScroll: false,
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: true,
                hasRecentUserScrollInput: true,
                userWheelDirection: .up,
                distanceFromBottom: 5,
                previousOffsetY: 1200,
                currentOffsetY: 1195,
                docHeightShrank: false
            ),
            .detachFromBottom
        )

        // While detached, document shrinkage bringing distanceFromBottom to 0 must NOT reattach.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveClipBoundsFollowAction(
                isProgrammaticAdjustment: false,
                isApplyingProgrammaticScroll: false,
                isUserDetachedFromBottom: true,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                hasRecentUserScrollInput: false,
                userWheelDirection: .none,
                distanceFromBottom: 0,
                previousOffsetY: 1000,
                currentOffsetY: 900,
                docHeightShrank: true
            ),
            .unchanged
        )

        // While detached, non-user bounds jitter near bottom must NOT reattach.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveClipBoundsFollowAction(
                isProgrammaticAdjustment: false,
                isApplyingProgrammaticScroll: false,
                isUserDetachedFromBottom: true,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                hasRecentUserScrollInput: false,
                userWheelDirection: .down,
                distanceFromBottom: 2,
                previousOffsetY: 1000,
                currentOffsetY: 1004,
                docHeightShrank: false
            ),
            .unchanged
        )

        // Active downward user scroll reaching bottom reattaches cleanly (both wheel `.down` and live-scroll `.none`).
        XCTAssertEqual(
            AgentTimelineScrollView.resolveClipBoundsFollowAction(
                isProgrammaticAdjustment: false,
                isApplyingProgrammaticScroll: false,
                isUserDetachedFromBottom: true,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: true,
                hasRecentUserScrollInput: true,
                userWheelDirection: .down,
                distanceFromBottom: 6,
                previousOffsetY: 1180,
                currentOffsetY: 1194,
                docHeightShrank: false
            ),
            .reattachToBottom
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolveClipBoundsFollowAction(
                isProgrammaticAdjustment: false,
                isApplyingProgrammaticScroll: false,
                isUserDetachedFromBottom: true,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: true,
                hasRecentUserScrollInput: true,
                userWheelDirection: .none,
                distanceFromBottom: 4,
                previousOffsetY: 1180,
                currentOffsetY: 1196,
                docHeightShrank: false
            ),
            .reattachToBottom
        )
    }

    func testEndLiveScrollAndKnobReleaseFollowDecisions() {
        // Attached user scrolling up 24pt and ending gesture must stay detached (never chase back down).
        XCTAssertEqual(
            AgentTimelineScrollView.resolveEndLiveScrollAction(
                isUserDetachedFromBottom: false,
                distanceFromBottom: 24,
                userWheelDirection: .up
            ),
            .detachFromBottom
        )

        // Detached user ending scroll near bottom without downward direction stays detached.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveEndLiveScrollAction(
                isUserDetachedFromBottom: true,
                distanceFromBottom: 3,
                userWheelDirection: .up
            ),
            .keepDetached
        )

        // Detached user scrolling downward into bottom zone reattaches.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveEndLiveScrollAction(
                isUserDetachedFromBottom: true,
                distanceFromBottom: 6,
                userWheelDirection: .down
            ),
            .reattachAtBottom
        )

        // Dragging knob upward even slightly (5pt) keeps detached; dragging downward to bottom reattaches.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveKnobReleaseAction(
                distanceFromBottom: 5,
                wasDetachedBeforeDrag: false,
                startOffsetY: 1000,
                endOffsetY: 995
            ),
            .detachFromBottom
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolveKnobReleaseAction(
                distanceFromBottom: 4,
                wasDetachedBeforeDrag: true,
                startOffsetY: 600,
                endOffsetY: 996
            ),
            .reattachAtBottom
        )
    }

    @MainActor
    func testTimelineDampedScrollerUserScrollLockAcrossStreamingGrowthAndShrinkage() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 600, height: 2_000))
        scrollView.documentView = docView
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let scroller = TimelineDampedScroller()
        scroller.isAutoChaseBottomOnResizeEnabled = true
        scroller.attach(to: scrollView)
        scroller.snapToBottom()
        XCTAssertTrue(scroller.isAtBottom)

        // Start a streaming chase, then simulate user scrolling up mid-chase.
        docView.setFrameSize(NSSize(width: 600, height: 2_080))
        _ = scroller.chaseBottom(omega: TimelineScrollPhysics.streamingFollowOmega)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 900))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scrollView)

        XCTAssertTrue(scroller.isUserDetachedFromBottom)
        let lockedY = scrollView.contentView.bounds.origin.y
        XCTAssertEqual(lockedY, 900, accuracy: 0.5)

        // Streaming continues growing document height -> scroll position stays strictly locked at 900.
        for extra in stride(from: CGFloat(100), through: 600, by: 100) {
            docView.setFrameSize(NSSize(width: 600, height: 2_080 + extra))
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
            XCTAssertEqual(scrollView.contentView.bounds.origin.y, 900, accuracy: 0.5)
            XCTAssertTrue(scroller.isUserDetachedFromBottom)
        }

        // Document shrinks temporarily to 1400 (clamping origin to 900 at bottom) -> still remains detached.
        docView.setFrameSize(NSSize(width: 600, height: 1_400))
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        XCTAssertTrue(scroller.isUserDetachedFromBottom)

        // Subsequent growth does NOT yank user downward.
        docView.setFrameSize(NSSize(width: 600, height: 2_400))
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.03))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 900, accuracy: 0.5)
        XCTAssertTrue(scroller.isUserDetachedFromBottom)

        // Explicit jumpToBottom resumes bottom follow.
        XCTAssertTrue(scroller.jumpToBottom(omega: 15.5))
        let deadline = Date(timeIntervalSinceNow: 1.5)
        while !scroller.isAtBottom && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(scroller.isAtBottom)
        XCTAssertFalse(scroller.isUserDetachedFromBottom)

        scroller.detach()
        window.close()
    }

    @MainActor
    func testSelectableTextViewSuppressesOuterScrollDuringSwiftUIUpdate() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 600, height: 2_000))
        let textView = AlmaSelectableMarkdownText.Pool.acquireInline()
        textView.frame = NSRect(x: 0, y: 1_500, width: 580, height: 400)
        docView.addSubview(textView)
        scrollView.documentView = docView
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        // Scroll to bottom so location 0 of `textView` (at y=1500) is above viewport [1600, 2000].
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 1_600))
        scrollView.reflectScrolledClipView(scrollView.contentView)

        textView.isUpdatingFromSwiftUI = true
        textView.textStorage?.setAttributedString(NSAttributedString(string: String(repeating: "line\n", count: 40)))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        textView.scroll(NSPoint(x: 0, y: 0))
        XCTAssertFalse(textView.scrollToVisible(NSRect(x: 0, y: 0, width: 100, height: 20)))
        textView.isUpdatingFromSwiftUI = false
        textView.scroll(NSPoint(x: 0, y: 0))
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 1_600, accuracy: 0.5)

        // Even when scrolled well above the text view, clearing a selection outside drag must not yank down.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 400))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        textView.isUpdatingFromSwiftUI = true
        textView.setSelectedRange(NSRange(location: 10, length: 5))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.isUpdatingFromSwiftUI = false
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 400, accuracy: 0.5)

        AlmaSelectableMarkdownText.Pool.releaseInline(textView)
        window.close()
    }

    @MainActor
    func testCollapseAboveKeepsBottomPinnedAndContractsUpOnlyWhenUnderFull() {
        // Post-turn collapse while attached at bottom must pin bottom immediately even after continuous pin disabled.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: -320,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false
            ),
            .pinToBottomImmediately
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: false,
                crossedFullThreshold: false,
                docHeightDelta: -320,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false
            ),
            .pinToBottomImmediately
        )

        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 600, height: 1_800))
        scrollView.documentView = docView
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let scroller = TimelineDampedScroller()
        scroller.attach(to: scrollView)
        scroller.snapToBottom()
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 1_200, accuracy: 0.5)

        // Collapse upper block leaving > 1 screen (1100 > 600): bottom stays pinned, older content pulls down.
        docView.setFrameSize(NSSize(width: 600, height: 1_100))
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 500, accuracy: 0.5)
        XCTAssertTrue(scroller.isAtBottom)
        XCTAssertFalse(scroller.isUserDetachedFromBottom)

        // Spurious non-user upward layout reset (e.g. SwiftUI HostingScrollView) must be clamped back to bottom immediately.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 500, accuracy: 0.5)
        XCTAssertFalse(scroller.isUserDetachedFromBottom)

        // Collapse further leaving < 1 screen (400 < 600): contracts upward to top origin 0.
        docView.setFrameSize(NSSize(width: 600, height: 400))
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        XCTAssertEqual(scrollView.contentView.bounds.origin.y, 0, accuracy: 0.5)
        XCTAssertTrue(scroller.isAtBottom)

        scroller.detach()
        window.close()
    }

    func testVirtualTimelineLayoutModelVisibleRangeHeightCommitAndCompensation() {
        var model = AlmaVirtualTimelineLayoutModel()
        let turnIDs = (0..<120).map { _ in UUID() }
        let inputs: [AlmaVirtualRowLayoutInput] = turnIDs.enumerated().map { idx, id in
            AlmaVirtualRowLayoutInput(
                rowKey: "row-\(idx)",
                turnID: id,
                scrollUUID: id,
                bucket: idx % 2 == 0 ? .turnHeader : .markdown,
                topSpacing: idx == 0 ? 0 : 10,
                estimatedHeight: 100
            )
        }
        model.update(items: inputs, topPadding: 14, bottomSpacerHeight: 40, widthHalfPt: 1400)
        XCTAssertEqual(model.count, 120)
        XCTAssertEqual(model.topOffset(forRowIndex: 0), 14)
        XCTAssertEqual(model.topOffset(forRowIndex: 1), 124)

        let visible = model.visibleIndexRange(visibleMinY: 2_200, visibleMaxY: 3_000, overscanTop: 200, overscanBottom: 200)
        XCTAssertGreaterThan(visible.lowerBound, 10)
        XCTAssertLessThan(visible.upperBound, 40)

        let beforeRow10 = model.topOffset(forRowIndex: 10) ?? 0
        let updateRes = model.commitMeasuredHeight(250, at: 5)
        XCTAssertTrue(updateRes.changed)
        XCTAssertEqual(updateRes.heightDelta, 150, accuracy: 0.5)
        XCTAssertEqual(model.topOffset(forRowIndex: 10) ?? 0, beforeRow10 + 150, accuracy: 0.5)

        // Row strictly above viewport triggers top scroll compensation; row below does not.
        XCTAssertEqual(
            AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                previousRowBottomY: updateRes.previousRowBottomY,
                heightDelta: updateRes.heightDelta,
                currentViewportTopY: 2_200,
                isUserPinnedToBottom: false
            ),
            150,
            accuracy: 0.5
        )
        XCTAssertEqual(
            AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                previousRowBottomY: 2_500,
                heightDelta: 150,
                currentViewportTopY: 2_200,
                isUserPinnedToBottom: false
            ),
            0,
            accuracy: 0.5
        )

        // Rebuilding with same width preserves measured height; width change invalidates it.
        model.update(items: inputs, topPadding: 14, bottomSpacerHeight: 40, widthHalfPt: 1400)
        XCTAssertEqual(model.contentHeights[5], 250, accuracy: 0.5)
        model.update(items: inputs, topPadding: 14, bottomSpacerHeight: 40, widthHalfPt: 1600)
        XCTAssertEqual(model.contentHeights[5], 100, accuracy: 0.5)
        XCTAssertFalse(model.isMeasured[5])
    }

    @MainActor
    func testScrollInteractionGateTokensImpulseAndCursorSettleNotification() {
        final class MockCursorTarget: AlmaScrollGatedCursorTarget {
            var refreshCount = 0
            func scrollGateDidSettleCursorRefresh() {
                refreshCount += 1
            }
        }

        let gate = AlmaScrollInteractionGate(settleDelayMs: 30)
        let target = MockCursorTarget()
        gate.registerCursorTarget(target)
        var beganCount = 0
        var settledCount = 0
        gate.onScrollBegan = { beganCount += 1 }
        gate.onScrollSettled = { settledCount += 1 }

        XCTAssertFalse(gate.isScrollActive)
        XCTAssertFalse(AlmaScrollInteractionGate.isAnyTimelineScrolling)

        gate.beginContinuousScroll(token: "liveScroll")
        XCTAssertTrue(gate.isScrollActive)
        XCTAssertTrue(AlmaScrollInteractionGate.isAnyTimelineScrolling)
        XCTAssertEqual(beganCount, 1)

        // Ending token starts debounce; must settle after delay and wake cursor targets.
        gate.endContinuousScroll(token: "liveScroll")
        XCTAssertTrue(gate.isScrollActive)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.09))
        XCTAssertFalse(gate.isScrollActive)
        XCTAssertFalse(AlmaScrollInteractionGate.isAnyTimelineScrolling)
        XCTAssertEqual(settledCount, 1)
        XCTAssertEqual(target.refreshCount, 1)

        // Immediate reset drops global count right away.
        gate.noteScrollImpulse()
        XCTAssertTrue(gate.isScrollActive)
        gate.resetImmediately()
        XCTAssertFalse(gate.isScrollActive)
        XCTAssertFalse(AlmaScrollInteractionGate.isAnyTimelineScrolling)
    }

    @MainActor
    func testVirtualTimelineControllerRecyclesCellsMeasuresSynchronouslyAndPinsSelection() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let controller = AlmaVirtualTimelineController()
        let scrollGate = AlmaScrollInteractionGate(settleDelayMs: 50)
        let rowStateStore = AlmaTimelineRowStateStore()
        let scroller = TimelineDampedScroller()
        scroller.scrollGate = scrollGate
        controller.scrollGate = scrollGate
        controller.rowStateStore = rowStateStore
        controller.dampedScroller = scroller

        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        window.contentView = controller.scrollView
        scroller.setUserDetachedFromBottom(true)
        scroller.attach(to: controller.scrollView)

        let threadID = UUID()
        let rowIDs = (0..<100).map { _ in UUID() }
        let rows: [AlmaVirtualTimelineController.RowDescriptor] = rowIDs.enumerated().map { idx, id in
            let height: CGFloat = (idx % 5 == 0) ? 180 : 60
            return AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "vrow-\(idx)",
                    turnID: id,
                    scrollUUID: id,
                    bucket: .markdown,
                    topSpacing: idx == 0 ? 0 : 10,
                    estimatedHeight: 80
                ),
                contentSignature: idx,
                buildView: {
                    AnyView(
                        Color.clear
                            .frame(height: height)
                    )
                }
            )
        }
        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 700,
            leadingInset: 20,
            trailingInset: 20,
            columnOriginX: 20,
            contentWidth: 660,
            topPadding: 14,
            bottomSpacerHeight: 40
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 660,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            coalescedProse: true,
            animationsPaused: false
        )
        controller.applyUpdate(threadID: threadID, rows: rows, geometry: geom, env: env)

        // Only visible + overscan rows should mount out of 100 total.
        XCTAssertGreaterThan(controller.mountedCellCount, 0)
        XCTAssertLessThan(controller.mountedCellCount, 30)
        // Row 0 had height 180 vs estimate 80; synchronous measurement must commit exact 180.
        XCTAssertEqual(controller.layoutModel.contentHeights[0], 180, accuracy: 1.0)
        XCTAssertEqual(controller.layoutModel.contentHeights[1], 60, accuracy: 1.0)

        // Pin row 0 (simulating active selection / highlighted turn), scroll far down to row 80.
        controller.pinnedTurnIDs = [rowIDs[0]]
        if let jumpY = controller.resolveAndPrepareJumpOffset(forTargetUUID: rowIDs[80], centerInViewport: false) {
            controller.scrubToTopOffsetY(jumpY)
        }
        XCTAssertLessThan(controller.mountedCellCount, 30)
        XCTAssertGreaterThan(controller.pooledCellCount, 0)
        // Pinned row 0 remains mounted and NOT hidden.
        let pinnedCell = controller.mountedCell(forRowKey: "vrow-0")
        XCTAssertNotNil(pinnedCell)
        XCTAssertEqual(pinnedCell?.isHidden, false)
        // Target row 80 is mounted and measured accurately (80 % 5 == 0 -> height 180).
        XCTAssertNotNil(controller.mountedCell(forRowKey: "vrow-80"))
        XCTAssertEqual(controller.layoutModel.contentHeights[80], 180, accuracy: 1.0)

        // Active scroll gate suppresses hitTest on documentView for non-click sweeps.
        scrollGate.beginContinuousScroll(token: "test")
        XCTAssertNil(controller.documentView?.hitTest(NSPoint(x: 100, y: 100)))
        scrollGate.resetImmediately()

        scroller.detach()
        window.close()
    }

    @MainActor
    func testMarkdownCoalescedProseDecorationFlagsAndRowStateStorePersistence() {
        let plainBlocks = MarkdownDocumentParser.parse("Simple paragraph without links or quotes.")
        var plainUnresolved: [String] = []
        let plainRes = MarkdownCoalescedProseBuilder.buildResult(
            blocks: plainBlocks,
            repoRootPath: nil,
            fontSize: 13.5,
            typography: MarkdownTypographyStyle.current(),
            colorScheme: .dark,
            preferCachedLinks: false,
            unresolvedLinkSources: &plainUnresolved
        )
        XCTAssertTrue(plainRes.decorationFlags.isEmpty)
        XCTAssertTrue(plainRes.blockquoteStripeSpans.isEmpty)
        XCTAssertFalse(plainRes.hasLinkOrUnderline)
        XCTAssertFalse(plainRes.containsCJKOrFullwidth)

        let quotedBlocks = MarkdownDocumentParser.parse("> 中文引用段落\n\n---\n\n## 标题")
        var quotedUnresolved: [String] = []
        let quotedRes = MarkdownCoalescedProseBuilder.buildResult(
            blocks: quotedBlocks,
            repoRootPath: nil,
            fontSize: 13.5,
            typography: MarkdownTypographyStyle.current(),
            colorScheme: .dark,
            preferCachedLinks: false,
            unresolvedLinkSources: &quotedUnresolved
        )
        XCTAssertTrue(quotedRes.decorationFlags.contains(.blockquoteStripe))
        XCTAssertTrue(quotedRes.decorationFlags.contains(.thematicRule))
        XCTAssertFalse(quotedRes.blockquoteStripeSpans.isEmpty)
        XCTAssertTrue(quotedRes.containsCJKOrFullwidth)

        let store = AlmaTimelineRowStateStore()
        var act = AlmaTimelineRowStateStore.ActivityClusterState()
        act.showTimelineView = true
        act.toolShowOutputByRowID["tool-1"] = true
        store.activityStatesByClusterID["cluster-a"] = act
        store.userBubbleStatesByKey["hdr-1"] = .init(showFullPrompt: true, isLongTextExpanded: true)
        store.mermaidShowSourceByKey["mermaid-1"] = true

        XCTAssertEqual(store.activityStatesByClusterID["cluster-a"]?.showTimelineView, true)
        XCTAssertEqual(store.activityStatesByClusterID["cluster-a"]?.toolShowOutputByRowID["tool-1"], true)
        XCTAssertEqual(store.userBubbleStatesByKey["hdr-1"]?.isLongTextExpanded, true)
        XCTAssertEqual(store.mermaidShowSourceByKey["mermaid-1"], true)

        store.clearAll()
        XCTAssertTrue(store.activityStatesByClusterID.isEmpty)
        XCTAssertTrue(store.userBubbleStatesByKey.isEmpty)
        XCTAssertTrue(store.mermaidShowSourceByKey.isEmpty)
    }

    @MainActor
    func testVirtualTimelineCellDynamicInternalCollapseShrinksImmediatelyWithoutBlankGap() {
        @Observable
        @MainActor
        final class ToggleModel {
            var expanded = true
        }

        struct CollapsibleProbeRow: View {
            let model: ToggleModel
            var body: some View {
                Color.clear
                    .frame(height: model.expanded ? 360 : 28)
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let controller = AlmaVirtualTimelineController()
        let scrollGate = AlmaScrollInteractionGate(settleDelayMs: 120)
        let scroller = TimelineDampedScroller()
        scroller.scrollGate = scrollGate
        controller.scrollGate = scrollGate
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        window.contentView = controller.scrollView
        scroller.setUserDetachedFromBottom(true)
        scroller.attach(to: controller.scrollView)

        let toggle = ToggleModel()
        let rowIDs = (0..<20).map { _ in UUID() }
        let rows: [AlmaVirtualTimelineController.RowDescriptor] = rowIDs.enumerated().map { idx, id in
            AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "dyn-\(idx)",
                    turnID: id,
                    scrollUUID: id,
                    bucket: idx == 0 ? .activity : .markdown,
                    topSpacing: idx == 0 ? 0 : 10,
                    estimatedHeight: idx == 0 ? 360 : 80
                ),
                contentSignature: idx,
                buildView: {
                    if idx == 0 {
                        return AnyView(CollapsibleProbeRow(model: toggle))
                    }
                    return AnyView(Color.clear.frame(height: 80))
                }
            )
        }
        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 700,
            leadingInset: 20,
            trailingInset: 20,
            columnOriginX: 20,
            contentWidth: 660,
            topPadding: 14,
            bottomSpacerHeight: 40
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 660,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            coalescedProse: true,
            animationsPaused: false
        )
        controller.applyUpdate(threadID: UUID(), rows: rows, geometry: geom, env: env)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))

        XCTAssertEqual(controller.layoutModel.contentHeights[0], 360, accuracy: 1.0)
        XCTAssertEqual(controller.layoutModel.topOffset(forRowIndex: 1) ?? 0, 384, accuracy: 1.0)

        // Simulate active streaming auto-scroll while the activity block collapses internally (no applyUpdate / signature change).
        scrollGate.beginContinuousScroll(token: "animation")
        toggle.expanded = false
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))

        XCTAssertEqual(controller.layoutModel.contentHeights[0], 28, accuracy: 1.0)
        XCTAssertEqual(controller.layoutModel.topOffset(forRowIndex: 1) ?? 0, 52, accuracy: 1.0)
        XCTAssertEqual(controller.mountedCell(forRowKey: "dyn-0")?.frame.height ?? 0, 28, accuracy: 1.0)
        XCTAssertEqual(controller.mountedCell(forRowKey: "dyn-1")?.frame.minY ?? 0, 52, accuracy: 1.0)

        scrollGate.resetImmediately()
        scroller.detach()
        window.close()
    }

    @MainActor
    func testSubLineHeightMetricWobbleDoesNotTriggerChaseScroll() {
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: 2.0,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: true,
                isChaseTimerActive: false
            ),
            .none
        )

        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: 17.0,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: true,
                isChaseTimerActive: false
            ),
            .chaseBottomCriticallyDamped
        )

        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: 2.0,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: true,
                isAutoChaseBottomOnResizeEnabled: false,
                hasPinnedOverlayActive: true,
                isChaseTimerActive: true
            ),
            .chaseBottomCriticallyDamped
        )
    }

    func testJumpToBottomFromFarDistancePlansBoundedPrepositionAndGlide() {
        let plan = AgentTimelineScrollView.resolveTimelineJumpPlan(
            currentOffsetY: 0,
            estimatedTargetOffsetY: 12_000,
            exactMountedTargetOffsetY: 12_000,
            viewportHeight: 800,
            maxOffsetY: 12_000,
            reduceMotion: false
        )
        XCTAssertEqual(plan.mode, .prepositionThenGlide)
        XCTAssertEqual(plan.prepositionOffsetY ?? -1, 12_000 - plan.leadDistance, accuracy: 0.5)
        XCTAssertEqual(plan.initialTargetOffsetY, 12_000, accuracy: 0.5)
    }

    @MainActor
    func testVirtualTimelineCellDynamicStreamingGrowthPreCommitsInSameRunLoopWithoutFrameLag() {
        @Observable
        final class StreamGrowthModel {
            var lineCount: Int = 1
        }

        struct GrowingProbeRow: View {
            let model: StreamGrowthModel
            var body: some View {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<model.lineCount, id: \.self) { idx in
                        Text("Thinking line \(idx)")
                            .font(.system(size: 13))
                            .frame(height: 18)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let controller = AlmaVirtualTimelineController()
        let scrollGate = AlmaScrollInteractionGate(settleDelayMs: 120)
        let scroller = TimelineDampedScroller()
        scroller.scrollGate = scrollGate
        controller.scrollGate = scrollGate
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)

        let growth = StreamGrowthModel()
        let rowID = UUID()
        let rows: [AlmaVirtualTimelineController.RowDescriptor] = [
            AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "stream-0",
                    turnID: rowID,
                    scrollUUID: rowID,
                    bucket: .activity,
                    topSpacing: 0,
                    estimatedHeight: 18
                ),
                contentSignature: 1,
                buildView: {
                    AnyView(GrowingProbeRow(model: growth))
                }
            )
        ]
        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 700,
            leadingInset: 20,
            trailingInset: 20,
            columnOriginX: 20,
            contentWidth: 660,
            topPadding: 14,
            bottomSpacerHeight: 40
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 660,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            liquidGlassEnabled: false,
            coalescedProse: true,
            animationsPaused: false
        )
        controller.applyUpdate(threadID: UUID(), rows: rows, geometry: geom, env: env)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))

        XCTAssertEqual(controller.layoutModel.contentHeights[0], 18, accuracy: 1.0)
        growth.lineCount = 3
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let cell = controller.mountedCell(forRowKey: "stream-0")
        XCTAssertEqual(controller.layoutModel.contentHeights[0], 54, accuracy: 1.0)
        XCTAssertEqual(cell?.frame.height ?? 0, 54, accuracy: 1.0)
        XCTAssertEqual(cell?.subviews.first?.frame.height ?? 0, 54, accuracy: 1.0)

        scroller.detach()
        window.close()
    }

    @MainActor
    func testVirtualTimelineNewestFirstPrewarmAndIdleTier2Warmup() {
        let turns: [AgentTurnRecord] = (0..<12).map { idx in
            let md = """
            ## Turn \(idx) 详细分析

            这是一段用于验证虚拟时间线首滚预热的中文段落，包含 **加粗** 与 `inlineCode_\(idx)`。

            ```swift
            func handleTurn\(idx)(_ value: Int) -> Int {
                return value + \(idx)
            }
            ```

            | 字段 | 值 |
            | --- | --- |
            | turn | \(idx) |
            | status | ok |
            """
            return AgentTurnRecord(
                userMessage: "问题 \(idx)",
                items: [AgentTurnItem(kind: .markdown(text: md))],
                status: .completed
            )
        }
        let thread = AgentThreadRecord(title: "Prewarm Order Test", turns: turns)

        // Newest-first collection must prioritize the bottom-most turns closest to initial viewport.
        let newestFirst = AgentTimelineScrollView.collectMarkdowns(
            in: 0..<turns.count,
            for: thread,
            isFlatAlmaMode: true,
            prioritizeNewestFirst: true
        )
        let oldestFirst = AgentTimelineScrollView.collectMarkdowns(
            in: 0..<turns.count,
            for: thread,
            isFlatAlmaMode: true,
            prioritizeNewestFirst: false
        )
        XCTAssertEqual(newestFirst.count, 12)
        XCTAssertTrue(newestFirst.first?.contains("Turn 11") == true)
        XCTAssertTrue(newestFirst.last?.contains("Turn 0") == true)
        XCTAssertTrue(oldestFirst.first?.contains("Turn 0") == true)

        // Mount virtual timeline scrolled to bottom and verify idle prewarm populates pools & Tier-2 caches upward.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 500),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let controller = AlmaVirtualTimelineController()
        let scrollGate = AlmaScrollInteractionGate(settleDelayMs: 60)
        let scroller = TimelineDampedScroller()
        scroller.scrollGate = scrollGate
        controller.scrollGate = scrollGate
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 500)
        window.contentView = controller.scrollView
        scroller.setUserDetachedFromBottom(true)
        scroller.attach(to: controller.scrollView)

        let rows: [AlmaVirtualTimelineController.RowDescriptor] = turns.enumerated().map { idx, turn in
            let md: String = {
                if case let .markdown(text)? = turn.items.first?.kind { return text }
                return ""
            }()
            return AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "prewarm-turn-\(idx)",
                    turnID: turn.id,
                    scrollUUID: turn.id,
                    bucket: .markdown,
                    topSpacing: idx == 0 ? 0 : 12,
                    estimatedHeight: 260
                ),
                contentSignature: idx + 1,
                prewarmMarkdown: md,
                buildView: {
                    AnyView(Color.clear.frame(height: 260))
                }
            )
        }
        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 720,
            leadingInset: 20,
            trailingInset: 20,
            columnOriginX: 20,
            contentWidth: 680,
            topPadding: 14,
            bottomSpacerHeight: 40
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 680,
            timelineViewportHeight: 500,
            useFlatConversation: true,
            useFlatSurface: true,
            liquidGlassEnabled: false,
            coalescedProse: true,
            animationsPaused: false,
            repoRootPath: nil
        )
        controller.applyUpdate(threadID: thread.id, rows: rows, geometry: geom, env: env)
        controller.scrubToTopOffsetY(max(0, controller.layoutModel.totalDocumentHeight - 500))

        // Step idle prewarm slices and confirm pools + offscreen Tier-2 caches warm cleanly.
        var steps = 0
        while steps < 40 {
            let hasMore = controller.stepIdlePrewarmSliceForTesting(budgetSeconds: 0.02)
            steps += 1
            if !hasMore { break }
        }
        XCTAssertGreaterThan(controller.pooledCellCount, 0)
        XCTAssertGreaterThan(controller.prewarmedMarkdownRowCountForTesting, 0)

        // Verify an offscreen earlier turn's code block attributed string & prestyled size are now cached.
        let typography = MarkdownTypographyStyle.current()
        let codeKey = MarkdownCodeNSAttributedCache.makeKey(
            kind: 0,
            code: "func handleTurn0(_ value: Int) -> Int {\n    return value + 0\n}",
            lang: "swift",
            isDark: true,
            fontSize: typography.baseFontSize,
            typography: typography
        )
        XCTAssertNotNil(MarkdownCodeNSAttributedCache.shared.get(codeKey))
        XCTAssertNotNil(MarkdownPrestyledSizeCache.shared.get(codeKey))

        controller.handleScrollBegan()
        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    func testCollapseScrollAnchorPolicyInViewportAndOverflowingScreen() {
        // 1. Header visible inside viewport with enough content below: stay anchored, zero transient floor.
        let inViewWithTail = AlmaVirtualTimelineLayoutModel.resolveCollapseScrollAnchor(
            headerDocY: 1_200,
            currentViewportTopY: 1_000,
            viewportHeight: 600,
            naturalNewDocumentHeight: 2_000,
            firstLineTopInset: 14
        )
        XCTAssertFalse(inViewWithTail.alignedHeaderToFirstLine)
        XCTAssertEqual(inViewWithTail.targetOriginY, 1_000, accuracy: 0.5)
        XCTAssertEqual(inViewWithTail.requiredTransientBottomPadding, 0, accuracy: 0.5)

        // 2. Header visible inside viewport near bottom of thread: stay anchored with temporary floor so above never drops.
        let inViewNearBottom = AlmaVirtualTimelineLayoutModel.resolveCollapseScrollAnchor(
            headerDocY: 1_200,
            currentViewportTopY: 1_000,
            viewportHeight: 600,
            naturalNewDocumentHeight: 1_360,
            firstLineTopInset: 14
        )
        XCTAssertFalse(inViewNearBottom.alignedHeaderToFirstLine)
        XCTAssertEqual(inViewNearBottom.targetOriginY, 1_000, accuracy: 0.5)
        XCTAssertEqual(inViewNearBottom.requiredTransientBottomPadding, 240, accuracy: 0.5)

        // 3. Tall tool list pushed header above viewport top: align collapsed header cleanly onto screen line 1.
        let overflowed = AlmaVirtualTimelineLayoutModel.resolveCollapseScrollAnchor(
            headerDocY: 1_200,
            currentViewportTopY: 1_850,
            viewportHeight: 600,
            naturalNewDocumentHeight: 1_360,
            firstLineTopInset: 14
        )
        XCTAssertTrue(overflowed.alignedHeaderToFirstLine)
        XCTAssertEqual(overflowed.targetOriginY, 1_186, accuracy: 0.5)
        XCTAssertEqual(overflowed.requiredTransientBottomPadding, 426, accuracy: 0.5)

        // 4. Offscreen row strictly above viewport compensates even when pinned to bottom.
        XCTAssertEqual(
            AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                previousRowBottomY: 800,
                heightDelta: 24,
                currentViewportTopY: 1_200,
                isUserPinnedToBottom: true
            ),
            24,
            accuracy: 0.5
        )

        // 5. Active chase timer is never interrupted by 0pt non-shrinking resize, and flat mode smoothly glides first overflow.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: 0.0,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: true,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: true
            ),
            .chaseBottomCriticallyDamped
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: true,
                docHeightDelta: 22.0,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: true,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false
            ),
            .chaseBottomCriticallyDamped
        )
    }

    @Observable
    @MainActor
    private final class StreamTextProbeModel {
        var text: String = "Line 1"
    }

    @Observable
    @MainActor
    private final class DynamicActivityHeightModel {
        var height: CGFloat = 320
    }

    @MainActor
    func testStreamingPreCommitObserverPreventsSingleFrameVerticalCenteringBounce() {
        struct NativeTextProbe: NSViewRepresentable {
            let text: String
            func makeNSView(context: Context) -> NSTextView {
                let tv = NSTextView(frame: .zero)
                tv.isEditable = false
                tv.isVerticallyResizable = true
                tv.isHorizontallyResizable = false
                tv.textContainer?.widthTracksTextView = false
                tv.textContainer?.lineFragmentPadding = 0
                tv.textContainerInset = .zero
                return tv
            }
            func updateNSView(_ nsView: NSTextView, context: Context) {
                if nsView.string != text {
                    nsView.string = text
                    nsView.invalidateIntrinsicContentSize()
                }
            }
            func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
                let w = proposal.width ?? 400
                nsView.string = text
                nsView.textContainer?.containerSize = NSSize(width: w, height: .greatestFiniteMagnitude)
                nsView.layoutManager?.ensureLayout(for: nsView.textContainer!)
                let used = nsView.layoutManager?.usedRect(for: nsView.textContainer!) ?? .zero
                return CGSize(width: w, height: max(14, ceil(used.height)))
            }
        }

        struct StreamProbeCell: View {
            let model: StreamTextProbeModel
            var body: some View {
                NativeTextProbe(text: model.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 500),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let controller = AlmaVirtualTimelineController()
        let scroller = TimelineDampedScroller()
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 500)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)
        window.orderBack(nil)

        let model = StreamTextProbeModel()
        let turnID = UUID()
        let rows: [AlmaVirtualTimelineController.RowDescriptor] = [
            AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "stream-text-0",
                    turnID: turnID,
                    scrollUUID: turnID,
                    bucket: .markdown,
                    topSpacing: 0,
                    estimatedHeight: 16
                ),
                contentSignature: 1,
                buildView: { AnyView(StreamProbeCell(model: model)) }
            )
        ]
        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 640,
            leadingInset: 20,
            trailingInset: 20,
            columnOriginX: 20,
            contentWidth: 600,
            topPadding: 14,
            bottomSpacerHeight: 40
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 600,
            timelineViewportHeight: 500,
            useFlatConversation: true,
            useFlatSurface: true,
            liquidGlassEnabled: false,
            coalescedProse: true,
            animationsPaused: false
        )
        controller.applyUpdate(threadID: UUID(), rows: rows, geometry: geom, env: env)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))

        var observedSubViewMinYs: [CGFloat] = []
        let postCAObserver = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            true,
            2_000_100
        ) { _, _ in
            MainActor.assumeIsolated {
                if let cell = controller.mountedCell(forRowKey: "stream-text-0"),
                   let hv = cell.subviews.first,
                   let tv = hv.subviews.first {
                    observedSubViewMinYs.append(tv.frame.minY)
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), postCAObserver, .commonModes)

        model.text = "Line 1\nLine 2\nLine 3"
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        CFRunLoopObserverInvalidate(postCAObserver)

        XCTAssertFalse(observedSubViewMinYs.isEmpty)
        for y in observedSubViewMinYs {
            XCTAssertEqual(y, 0, accuracy: 0.5, "TextView must remain top-aligned (0.0) on every committed frame without -ΔH/2 bounce")
        }
        let finalHeight = controller.layoutModel.contentHeights[0]
        XCTAssertGreaterThan(finalHeight, 32)
        XCTAssertEqual(controller.mountedCell(forRowKey: "stream-text-0")?.frame.height ?? 0, finalHeight, accuracy: 0.5)

        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    @MainActor
    func testStreamingTransientContractionAndToolCollapseAnchoring() {
        struct DynamicBoxRow: View {
            let model: DynamicActivityHeightModel
            var body: some View {
                Color.clear.frame(height: model.height)
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let controller = AlmaVirtualTimelineController()
        let scroller = TimelineDampedScroller()
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 600)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)
        window.orderBack(nil)

        let threadID = UUID()
        let actModel = DynamicActivityHeightModel()
        var tailHeight: CGFloat = 120
        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 640,
            leadingInset: 20,
            trailingInset: 20,
            columnOriginX: 20,
            contentWidth: 600,
            topPadding: 14,
            bottomSpacerHeight: 40
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 600,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            liquidGlassEnabled: false,
            coalescedProse: true,
            animationsPaused: false
        )

        func makeRows(tailSig: Int, currentTailH: CGFloat) -> [AlmaVirtualTimelineController.RowDescriptor] {
            var list: [AlmaVirtualTimelineController.RowDescriptor] = []
            for idx in 0..<6 {
                let tid = UUID()
                list.append(AlmaVirtualTimelineController.RowDescriptor(
                    layoutInput: AlmaVirtualRowLayoutInput(
                        rowKey: "old-\(idx)",
                        turnID: tid,
                        scrollUUID: tid,
                        bucket: .markdown,
                        topSpacing: idx == 0 ? 0 : 12,
                        estimatedHeight: 160
                    ),
                    contentSignature: 1,
                    buildView: { AnyView(Color.clear.frame(height: 160)) }
                ))
            }
            let actTurn = UUID()
            list.append(AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "blk-\(actTurn.uuidString)-cluster-1",
                    turnID: actTurn,
                    scrollUUID: nil,
                    bucket: .activity,
                    topSpacing: 12,
                    estimatedHeight: 320
                ),
                contentSignature: 1,
                buildView: { AnyView(DynamicBoxRow(model: actModel)) }
            ))
            list.append(AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "tail-reply",
                    turnID: actTurn,
                    scrollUUID: nil,
                    bucket: .markdown,
                    topSpacing: 10,
                    estimatedHeight: currentTailH
                ),
                contentSignature: tailSig,
                buildView: { AnyView(Color.clear.frame(height: currentTailH)) }
            ))
            return list
        }

        let initialRows = makeRows(tailSig: 1, currentTailH: tailHeight)
        let activityRowKey = initialRows[6].layoutInput.rowKey
        controller.applyUpdate(threadID: threadID, rows: initialRows, geometry: geom, env: env)
        scroller.snapToBottom()
        scroller.isAutoChaseBottomOnResizeEnabled = true
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))

        // 1. Transient streaming contraction on tail row must NOT drop older content downward.
        let originBeforeContract = controller.scrollView.contentView.bounds.origin.y
        let oldRow5TopBefore = controller.layoutModel.topOffset(forRowIndex: 5) ?? 0
        let oldRow5ScreenYBefore = oldRow5TopBefore - originBeforeContract
        tailHeight = 98
        controller.applyUpdate(threadID: threadID, rows: makeRows(tailSig: 2, currentTailH: tailHeight), geometry: geom, env: env)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        let originAfterContract = controller.scrollView.contentView.bounds.origin.y
        let oldRow5ScreenYAfter = (controller.layoutModel.topOffset(forRowIndex: 5) ?? 0) - originAfterContract
        XCTAssertEqual(oldRow5ScreenYAfter, oldRow5ScreenYBefore, accuracy: 0.5)
        XCTAssertGreaterThan(controller.layoutModel.transientBottomPadding, 20)

        // 2. Collapse in-viewport tool group: header & older content stay fixed, tail reply contracts UPWARD.
        let actTopBefore = controller.layoutModel.topOffset(forRowIndex: 6) ?? 0
        let tailTopBefore = controller.layoutModel.topOffset(forRowIndex: 7) ?? 0
        let originBeforeCollapse = controller.scrollView.contentView.bounds.origin.y
        XCTAssertGreaterThanOrEqual(actTopBefore, originBeforeCollapse)
        controller.collapseCoordinator.noteWillCollapse(
            clusterID: "cluster-1",
            rowKey: activityRowKey,
            headerLocalMinY: 0,
            isUserInitiated: true
        )
        actModel.height = 32
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let originAfterCollapse = controller.scrollView.contentView.bounds.origin.y
        let tailTopAfter = controller.layoutModel.topOffset(forRowIndex: 7) ?? 0
        XCTAssertEqual(originAfterCollapse, originBeforeCollapse, accuracy: 0.5)
        XCTAssertLessThan(tailTopAfter, tailTopBefore - 250)

        // 3. Re-expand tool group past viewport height (1200pt > 600pt), scroll to bottom so header is offscreen above,
        //    then collapse: collapsed header must land cleanly on screen line 1 (topPadding = 14).
        actModel.height = 1_200
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        scroller.snapToBottom()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        let actTopOverflow = controller.layoutModel.topOffset(forRowIndex: 6) ?? 0
        XCTAssertLessThan(actTopOverflow, controller.scrollView.contentView.bounds.origin.y)
        controller.collapseCoordinator.noteWillCollapse(
            clusterID: "cluster-1",
            rowKey: activityRowKey,
            headerLocalMinY: 0,
            isUserInitiated: true
        )
        actModel.height = 32
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(
            controller.scrollView.contentView.bounds.origin.y,
            max(0, actTopOverflow - geom.topPadding),
            accuracy: 1.0
        )

        // 4. Scrolling up and settling silently reclaims excess transient bottom floor.
        scroller.setUserDetachedFromBottom(true)
        controller.scrubToTopOffsetY(0)
        controller.handleScrollSettled()
        XCTAssertEqual(controller.layoutModel.transientBottomPadding, 0, accuracy: 0.5)

        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    @MainActor
    func testParallelToolStatusMonotonicityAndAntigravityReconciliation() {
        let now = Date()
        var turn = AgentTurnRecord(userMessage: "check files", status: .running)
        let startTimes: [String: Date] = ["read-1": now, "read-2": now, "read-3": now]

        // 1. Terminal tool status must never regress on duplicate toolCallStarted or late non-terminal toolCallUpdated.
        _ = turn.apply(
            delta: .toolCallStarted(id: "read-1", title: "Read AlmaVirtualTimelineList.swift:835-905", kind: "read", input: nil, segmentKey: "read"),
            now: now,
            toolStartTimes: startTimes
        )
        _ = turn.apply(
            delta: .toolCallUpdated(id: "read-1", title: nil, status: .outputAvailable, input: nil, output: "ok"),
            now: now.addingTimeInterval(0.2),
            toolStartTimes: startTimes
        )
        _ = turn.apply(
            delta: .toolCallStarted(id: "read-1", title: "Read AlmaVirtualTimelineList.swift:835-905", kind: "read", input: nil, segmentKey: "read"),
            now: now.addingTimeInterval(0.3),
            toolStartTimes: startTimes
        )
        _ = turn.apply(
            delta: .toolCallUpdated(id: "read-1", title: nil, status: .inputAvailable, input: nil, output: nil),
            now: now.addingTimeInterval(0.4),
            toolStartTimes: startTimes
        )
        if case let .toolCall(_, _, _, _, _, status, _, _)? = turn.items.first?.kind {
            XCTAssertEqual(status, .outputAvailable, "Completed tool must never regress to running/blinking")
        } else {
            XCTFail("Expected toolCall item")
        }

        // 2. Turn completion settles any leftover running non-question tool calls while preserving ask_question.
        _ = turn.apply(
            delta: .toolCallStarted(id: "read-2", title: "Read Foo.swift", kind: "read", input: nil, segmentKey: "read"),
            now: now,
            toolStartTimes: startTimes
        )
        _ = turn.apply(
            delta: .toolCallStarted(id: "q-1", title: "ask_question", kind: "ask_question", input: nil, segmentKey: nil),
            now: now,
            toolStartTimes: startTimes
        )
        _ = turn.apply(delta: .turnCompleted(stopReason: "end_turn"), now: now.addingTimeInterval(1.0), toolStartTimes: startTimes)
        let statusesByID: [String: ToolCallStatus] = Dictionary(uniqueKeysWithValues: turn.items.compactMap { item in
            if case let .toolCall(id, _, _, _, _, status, _, _) = item.kind { return (id, status) }
            return nil
        })
        XCTAssertEqual(statusesByID["read-2"], .outputAvailable)
        XCTAssertEqual(statusesByID["q-1"], .inputStreaming)

        // 3. Antigravity status-omitted tool_call_update with non-empty output resolves to .outputAvailable.
        var suppressed: Set<String> = []
        var sawSwarm = false
        var sawDelegated = false
        let updateParams = JSONValue.object([
            "update": .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("read-no-status"),
                "title": .string("Read AlmaVirtualTimelineList.swift:835-905"),
                "rawOutput": .string("Showing lines 835-905")
            ])
        ])
        let parsed = AntigravityDriver.parseSessionUpdate(
            updateParams,
            rootSessionID: nil,
            knownTaskStepToolCallIDs: &suppressed,
            sawSwarmActivity: &sawSwarm,
            sawDelegatedChildActivity: &sawDelegated
        )
        if case let .toolCallUpdated(id, _, status, _, output)? = parsed.first {
            XCTAssertEqual(id, "read-no-status")
            XCTAssertEqual(status, .outputAvailable)
            XCTAssertEqual(output, "Showing lines 835-905")
        } else {
            XCTFail("Expected .toolCallUpdated with .outputAvailable")
        }

        // 4. AntigravityToolCallTracker reconciles read/view/edit tools (even with missing kind) while leaving execute untouched.
        var tracker = AntigravityToolCallTracker()
        _ = tracker.process(.toolCallStarted(id: "r1", title: "Read AlmaVirtualTimelineList.swift:835-905", kind: nil, input: nil, segmentKey: nil))
        _ = tracker.process(.toolCallStarted(id: "e1", title: "Edit Foo.swift", kind: "edit", input: nil, segmentKey: "edit"))
        _ = tracker.process(.toolCallStarted(id: "cmd1", title: "swift build", kind: "execute", input: "swift build", segmentKey: "execute"))
        let emitted = tracker.process(.thinkingDelta("Next thought"))
        let completedIDs = emitted.compactMap { delta -> String? in
            if case let .toolCallUpdated(id, _, status, _, _) = delta, status == .outputAvailable {
                return id
            }
            return nil
        }
        XCTAssertEqual(completedIDs, ["r1", "e1"])
        XCTAssertFalse(completedIDs.contains("cmd1"), "Execute commands must not be auto-closed on thinkingDelta")
    }

    @MainActor
    func testDirectFlightSmallContractionChaseAndPostStreamGraceFloorRelease() {
        // 1. Small inline contraction during active streaming chase glides smoothly instead of hard snapping,
        // while a large intentional collapse still pins immediately.
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: -6.0,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: true,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false,
                minChaseLineDelta: 1.5,
                allowSmoothSmallContractionChase: true
            ),
            .chaseBottomCriticallyDamped
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolveDocumentResizeScrollAction(
                isUserDetachedFromBottom: false,
                isDraggingScrollerKnob: false,
                isUserLiveScrolling: false,
                isContentFull: true,
                crossedFullThreshold: false,
                docHeightDelta: -64.0,
                isSynchronousFollowActive: false,
                isContinuousBottomPinEnabled: false,
                isAutoChaseBottomOnResizeEnabled: true,
                hasPinnedOverlayActive: false,
                isChaseTimerActive: false,
                minChaseLineDelta: 1.5,
                allowSmoothSmallContractionChase: true
            ),
            .pinToBottomImmediately
        )

        // 2. Post-stream grace keeps streaming follow active briefly and notifies floor release once expired.
        let scroller = TimelineDampedScroller()
        var floorReleaseTriggered = false
        scroller.onPostStreamGraceExpired = {
            floorReleaseTriggered = true
        }
        scroller.beginPostStreamGrace(duration: 0.08)
        XCTAssertTrue(scroller.isPostStreamGraceActive)
        let deadline = Date(timeIntervalSinceNow: 0.5)
        while !floorReleaseTriggered && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(floorReleaseTriggered)
        XCTAssertFalse(scroller.isPostStreamGraceActive)
    }

    @MainActor
    func testFarJumpUsesZeroPlaceholdersAndExpandedWarmPools() {
        let controller = AlmaVirtualTimelineController()
        let scroller = TimelineDampedScroller()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 680, height: 600)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)

        let threadID = UUID()
        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 680,
            leadingInset: 16,
            trailingInset: 16,
            columnOriginX: 16,
            contentWidth: 648,
            topPadding: 14,
            bottomSpacerHeight: 80
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 648,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            coalescedProse: true,
            animationsPaused: false
        )

        let rows: [AlmaVirtualTimelineController.RowDescriptor] = (0..<120).map { idx in
            let rowKey = "dense-row-\(idx)"
            return AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: rowKey,
                    turnID: threadID,
                    scrollUUID: idx == 0 ? threadID : nil,
                    bucket: idx % 3 == 0 ? .activity : .markdown,
                    topSpacing: 10,
                    estimatedHeight: 72
                ),
                contentSignature: idx + 1,
                buildView: { AnyView(Color.clear.frame(height: 84)) }
            )
        }

        // Verify directional overscan policy trims trailing side during jumps/fast scrolling.
        let jumpDown = AlmaVirtualTimelineController.resolveOverscanInsets(
            viewportHeight: 600,
            isProgrammaticJump: true,
            isFastScrolling: false,
            scrollDirection: 1
        )
        XCTAssertLessThan(jumpDown.top, jumpDown.bottom)
        XCTAssertEqual(jumpDown.top, 96, accuracy: 0.5)

        controller.applyUpdate(threadID: threadID, rows: rows, geometry: geom, env: env)
        scroller.snapToBottom()
        controller.syncVisibleCells(forceReconfigure: false)

        // Run idle prewarm slices so the expanded reuse pool warms ahead of scrolling.
        for _ in 0..<24 {
            if !controller.stepIdlePrewarmSliceForTesting(budgetSeconds: 0.01) {
                break
            }
        }
        XCTAssertGreaterThanOrEqual(controller.pooledCellCount, 8)
        XCTAssertGreaterThanOrEqual(controller.materializedPoolCellCountForTesting, 8)
        XCTAssertEqual(controller.placeholderCountForTesting, 0)
        XCTAssertTrue(controller.layoutModel.isMeasured.prefix(controller.rowCount).allSatisfy { $0 })

        // Warm offscreen row heights directly and measure from row 0..40, then start an eased jump to top.
        let gen = scroller.beginProgrammaticTimelineJump()
        _ = scroller.scrollToTopOffsetEased(0, duration: 0.35, programmaticGeneration: gen)
        XCTAssertTrue(scroller.isEasedJumpFlightFarFromTarget)
        XCTAssertTrue(scroller.isHighVelocityJumpFlight)

        // Move clip mid-flight into middle rows while high-velocity jump is active: every core-visible real cell
        // must mount without blank gaps or fake placeholders.
        controller.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 4200))
        controller.scrollView.reflectScrolledClipView(controller.scrollView.contentView)
        controller.syncVisibleCells(forceReconfigure: false)
        XCTAssertEqual(controller.placeholderCountForTesting, 0)
        let midCoreRange = controller.layoutModel.visibleIndexRange(
            visibleMinY: 4200,
            visibleMaxY: 4800,
            overscanTop: 0,
            overscanBottom: 0
        )
        XCTAssertFalse(midCoreRange.isEmpty)
        for idx in midCoreRange {
            XCTAssertNotNil(
                controller.mountedCell(forRowKey: "dense-\(idx)"),
                "Visible mid-flight row dense-\(idx) must render real content without blank screen"
            )
        }

        scroller.finishProgrammaticTimelineJump(generation: gen)
        scroller.stop()
        controller.handleScrollSettled()
        XCTAssertEqual(controller.placeholderCountForTesting, 0)
        XCTAssertGreaterThan(controller.mountedCellCount, 0)

        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    @MainActor
    func testMarkdownPreviewPrewarmsExpandedPoolAndJumpsWithPreMountedDestination() {
        let mdController = AlmaVirtualMarkdownPreviewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        mdController.scrollView.frame = NSRect(x: 0, y: 0, width: 760, height: 560)
        window.contentView = mdController.scrollView
        mdController.scrollView.layoutSubtreeIfNeeded()

        let longMarkdown = (0..<90).map { idx in
            "## Section \(idx)\n\nParagraph \(idx) with details about rendering, cell reuse pools, and smooth real-content scrolling across long documents.\n"
        }.joined(separator: "\n")

        mdController.applyDocument(
            documentKey: "smooth-scroll-md-test",
            markdown: longMarkdown,
            repoRootPath: nil,
            note: nil,
            colorScheme: .dark,
            typography: .current(),
            viewportSize: CGSize(width: 760, height: 560),
            onOpenURL: { _ in .systemAction },
            onExternalSelectionChanged: { _ in },
            onViewerAskSelection: { _, _ in },
            onViewerQuoteSelection: { _, _ in },
            makeDocumentContextMenuItems: nil
        )
        XCTAssertGreaterThan(mdController.rowCount, 12)

        for _ in 0..<40 {
            if !mdController.stepIdlePrewarmSliceForTesting(budgetSeconds: 0.01) {
                break
            }
        }
        XCTAssertGreaterThanOrEqual(mdController.pooledCellCount, 8)
        XCTAssertGreaterThanOrEqual(mdController.materializedPoolCellCountForTesting, 8)
        XCTAssertGreaterThan(mdController.prewarmedRowCountForTesting, 8)

        let beforeY = mdController.scrollView.contentView.bounds.origin.y
        mdController.performKeyboardScrollAction(.jumpToBottom)
        let afterFrame0Y = mdController.scrollView.contentView.bounds.origin.y
        XCTAssertGreaterThan(afterFrame0Y, beforeY, "Markdown preview keyboard jump must step on Frame-0")

        let deadline = Date(timeIntervalSinceNow: 0.9)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
            if mdController.visibleRangeForTesting.upperBound >= mdController.rowCount {
                break
            }
        }
        XCTAssertGreaterThan(mdController.mountedCellCount, 0)
        mdController.dismantle()
        window.close()
    }

    @MainActor
    func testComposerSpacerResizeCommitsAtomicallyWithoutConsumingTransientPaddingOrDroppingOnSend() {
        let controller = AlmaVirtualTimelineController()
        let scroller = TimelineDampedScroller()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 680, height: 600)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)

        let threadID = UUID()
        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 680,
            leadingInset: 16,
            trailingInset: 16,
            columnOriginX: 16,
            contentWidth: 648,
            topPadding: 14,
            bottomSpacerHeight: 80
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 648,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            coalescedProse: true,
            animationsPaused: false
        )

        let rows: [AlmaVirtualTimelineController.RowDescriptor] = (0..<14).map { idx in
            AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "msg-\(idx)",
                    turnID: threadID,
                    scrollUUID: nil,
                    bucket: .markdown,
                    topSpacing: 10,
                    estimatedHeight: 100
                ),
                contentSignature: idx + 1,
                buildView: { AnyView(Color.clear.frame(height: 100)) }
            )
        }
        controller.applyUpdate(threadID: threadID, rows: rows, geometry: geom, env: env)
        scroller.snapToBottom()

        // 1. Growing composer dock while pinned at bottom shifts origin.y atomically by +60pt in the same call.
        let originBeforeGrow = controller.scrollView.contentView.bounds.origin.y
        controller.updateBottomSpacerHeight(140)
        let originAfterGrow = controller.scrollView.contentView.bounds.origin.y
        XCTAssertEqual(originAfterGrow - originBeforeGrow, 60, accuracy: 1.0)

        // 2. While programmatic send jump is armed, clearing multiline draft (shrinking spacer) must not yank viewport downward.
        let originBeforeSendClear = controller.scrollView.contentView.bounds.origin.y
        let sendGen = scroller.beginProgrammaticTimelineJump()
        controller.updateBottomSpacerHeight(80)
        let originAfterSendClear = controller.scrollView.contentView.bounds.origin.y
        XCTAssertEqual(originAfterSendClear, originBeforeSendClear, accuracy: 1.0)
        scroller.finishProgrammaticTimelineJump(generation: sendGen)

        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    private struct TimelineAutoCollapseBoxView: View {
        let model: DynamicActivityHeightModel
        var body: some View { Color.clear.frame(height: model.height) }
    }

    @MainActor
    func testAutoCollapseAfterTallThinkingAndSteerMidThinkingFinalizesOldCluster() {
        // 1. Mid-thinking steer finalizes prior thinking cluster so upper thinking never stays live/re-streams.
        let turnID = UUID()
        let oldThinkID = UUID()
        let steerID = UUID()
        let newThinkID = UUID()
        let turn = AgentTurnRecord(
            id: turnID,
            userMessage: "Analyze and stream",
            items: [
                AgentTurnItem(id: oldThinkID, kind: .thinking(text: "Old thinking paragraph", isStreaming: true, durationSeconds: nil)),
                AgentTurnItem(id: steerID, kind: .userSteerMessage(text: "Switch focus", fullPrompt: nil, attachments: [], timestamp: Date())),
                AgentTurnItem(id: newThinkID, kind: .thinking(text: "New thinking paragraph", isStreaming: true, durationSeconds: nil))
            ],
            status: .running
        )
        let layout = AlmaFlatTurnLayoutBuilder.resolve(for: turn, toolDisclosureMode: .collapsed)
        let activityClusters = layout.blocks.compactMap { block -> (String, Set<UUID>, Bool)? in
            if case let .activityCluster(id, _, activeThinkingIDs, isTrailingLive, _) = block {
                return (id, activeThinkingIDs, isTrailingLive)
            }
            return nil
        }
        XCTAssertEqual(activityClusters.count, 2)
        XCTAssertTrue(activityClusters[0].1.isEmpty, "Old thinking segment above steer must never stay in activeThinkingIDs")
        XCTAssertFalse(activityClusters[0].2, "Old thinking segment above steer must not be trailing-live")
        XCTAssertEqual(activityClusters[1].1, [newThinkID])
        XCTAssertTrue(activityClusters[1].2)

        // 2. Non-user auto-collapse of an overflow-tall thinking cluster while pinned at bottom aligns header cleanly without downward pull.
        let thinkModel = DynamicActivityHeightModel()
        thinkModel.height = 1_050
        let controller = AlmaVirtualTimelineController()
        let scroller = TimelineDampedScroller()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 680, height: 600)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)

        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 680,
            leadingInset: 16,
            trailingInset: 16,
            columnOriginX: 16,
            contentWidth: 648,
            topPadding: 14,
            bottomSpacerHeight: 80
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 648,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            coalescedProse: true,
            animationsPaused: false
        )

        var rows: [AlmaVirtualTimelineController.RowDescriptor] = (0..<6).map { idx in
            AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "pre-\(idx)",
                    turnID: turnID,
                    scrollUUID: nil,
                    bucket: .markdown,
                    topSpacing: 10,
                    estimatedHeight: 160
                ),
                contentSignature: 1,
                buildView: { AnyView(Color.clear.frame(height: 160)) }
            )
        }
        let thinkRowKey = "think-row"
        rows.append(AlmaVirtualTimelineController.RowDescriptor(
            layoutInput: AlmaVirtualRowLayoutInput(
                rowKey: thinkRowKey,
                turnID: turnID,
                scrollUUID: nil,
                bucket: .activity,
                topSpacing: 14,
                estimatedHeight: 1_050
            ),
            contentSignature: 1,
            buildView: { AnyView(TimelineAutoCollapseBoxView(model: thinkModel)) }
        ))
        rows.append(AlmaVirtualTimelineController.RowDescriptor(
            layoutInput: AlmaVirtualRowLayoutInput(
                rowKey: "reply-row",
                turnID: turnID,
                scrollUUID: nil,
                bucket: .markdownProse,
                topSpacing: 10,
                estimatedHeight: 32
            ),
            contentSignature: 1,
            buildView: { AnyView(Color.clear.frame(height: 32)) }
        ))

        controller.applyUpdate(threadID: turnID, rows: rows, geometry: geom, env: env)
        scroller.snapToBottom()
        scroller.isAutoChaseBottomOnResizeEnabled = true
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))

        let thinkTop = controller.layoutModel.topOffset(forRowIndex: 6) ?? 0
        XCTAssertLessThan(thinkTop, controller.scrollView.contentView.bounds.origin.y)

        controller.collapseCoordinator.noteWillCollapse(
            clusterID: "think-cluster",
            rowKey: thinkRowKey,
            headerLocalMinY: 0,
            isUserInitiated: false
        )
        thinkModel.height = 36
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        // Viewport anchors cleanly on the collapsed thinking header rather than yanking older turns downward.
        XCTAssertEqual(
            controller.scrollView.contentView.bounds.origin.y,
            max(0, thinkTop - geom.topPadding),
            accuracy: 1.5
        )

        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    @MainActor
    func testBatchPremeasureMatchesSequentialOffsetsAndUpwardWindowExpansionKeepsAnchor() {
        var batchModel = AlmaVirtualTimelineLayoutModel()
        var seqModel = AlmaVirtualTimelineLayoutModel()
        let threadID = UUID()
        let items: [AlmaVirtualRowLayoutInput] = (0..<40).map { idx in
            AlmaVirtualRowLayoutInput(
                rowKey: "b-\(idx)",
                turnID: threadID,
                scrollUUID: nil,
                bucket: .markdown,
                topSpacing: idx == 0 ? 0 : 12,
                estimatedHeight: 60
            )
        }
        batchModel.update(items: items, topPadding: 14, bottomSpacerHeight: 40, widthHalfPt: 1200)
        seqModel.update(items: items, topPadding: 14, bottomSpacerHeight: 40, widthHalfPt: 1200)

        let updates: [(index: Int, height: CGFloat)] = [
            (0, 140), (3, 95), (10, 210), (19, 32), (25, 180), (38, 110)
        ]
        let viewportTopY: CGFloat = 1000
        var seqAbove: CGFloat = 0
        for u in updates {
            let res = seqModel.commitMeasuredHeight(u.height, at: u.index)
            seqAbove += AlmaVirtualTimelineLayoutModel.anchoredScrollCompensationDelta(
                previousRowBottomY: res.previousRowBottomY,
                heightDelta: res.heightDelta,
                currentViewportTopY: viewportTopY + seqAbove,
                isUserPinnedToBottom: false
            )
        }
        let batchRes = batchModel.commitMeasuredHeightsBatch(
            updates,
            viewportTopY: viewportTopY,
            isPinnedToBottom: false
        )
        XCTAssertEqual(batchRes.changedCount, updates.count)
        XCTAssertEqual(batchRes.aboveDelta, seqAbove, accuracy: 0.5)
        XCTAssertEqual(batchModel.totalDocumentHeight, seqModel.totalDocumentHeight, accuracy: 0.5)
        for idx in items.indices {
            XCTAssertEqual(batchModel.contentTopY[idx], seqModel.contentTopY[idx], accuracy: 0.5)
            XCTAssertEqual(batchModel.contentHeights[idx], seqModel.contentHeights[idx], accuracy: 0.5)
        }

        // Upward window expansion (e.g. clicking an older turn in right timeline) must shift viewport atomically
        // so currently mounted bottom rows stay on screen without unmounting/cold-mounting wrong middle rows.
        let controller = AlmaVirtualTimelineController()
        let scroller = TimelineDampedScroller()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 680, height: 600)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)

        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 680,
            leadingInset: 16,
            trailingInset: 16,
            columnOriginX: 16,
            contentWidth: 648,
            topPadding: 14,
            bottomSpacerHeight: 80
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 648,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            coalescedProse: true,
            animationsPaused: false
        )

        let tailUUID = UUID()
        let tailRows: [AlmaVirtualTimelineController.RowDescriptor] = (20..<40).map { idx in
            AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "turn-\(idx)",
                    turnID: threadID,
                    scrollUUID: idx == 39 ? tailUUID : nil,
                    bucket: .markdown,
                    topSpacing: idx == 20 ? 18 : 10,
                    estimatedHeight: 100
                ),
                contentSignature: idx + 1,
                buildView: { AnyView(Color.clear.frame(height: 100)) }
            )
        }
        controller.applyUpdate(threadID: threadID, rows: tailRows, geometry: geom, env: env)
        scroller.snapToBottom()
        controller.syncVisibleCells(forceReconfigure: false)
        let originBeforeExpand = controller.scrollView.contentView.bounds.origin.y
        XCTAssertNotNil(controller.mountedCell(forRowKey: "turn-39"))

        let headUUID = UUID()
        let expandedRows: [AlmaVirtualTimelineController.RowDescriptor] = (0..<40).map { idx in
            AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "turn-\(idx)",
                    turnID: threadID,
                    scrollUUID: idx == 0 ? headUUID : (idx == 39 ? tailUUID : nil),
                    bucket: .markdown,
                    topSpacing: idx == 0 ? 0 : 10,
                    estimatedHeight: 100
                ),
                contentSignature: idx + 1,
                buildView: { AnyView(Color.clear.frame(height: 100)) }
            )
        }
        controller.applyUpdate(threadID: threadID, rows: expandedRows, geometry: geom, env: env)
        let originAfterExpand = controller.scrollView.contentView.bounds.origin.y
        XCTAssertGreaterThan(originAfterExpand, originBeforeExpand + 1_500)
        XCTAssertNotNil(controller.mountedCell(forRowKey: "turn-39"))

        // Animated timeline jump lookup without synchronous mounting must resolve offset without mounting cold target row,
        // and takeoff must defer destination pre-mounting until progress advances past takeoff.
        let targetY = controller.resolveAndPrepareJumpOffset(
            forTargetUUID: headUUID,
            centerInViewport: false,
            measureTargetIfNeeded: false
        )
        XCTAssertNotNil(targetY)
        XCTAssertNil(controller.mountedCell(forRowKey: "turn-0"))

        let gen = scroller.beginProgrammaticTimelineJump()
        let started = scroller.scrollToTopOffsetEased(
            targetY ?? 0,
            duration: 0.42,
            programmaticGeneration: gen
        )
        XCTAssertNotNil(started)
        // Immediate Frame-0 takeoff step moves off the resting bottom without stalling on cold destination rows.
        XCTAssertLessThan(controller.scrollView.contentView.bounds.origin.y, originAfterExpand)
        XCTAssertLessThan(scroller.easedScrollProgress, 0.20)
        XCTAssertNil(controller.mountedCell(forRowKey: "turn-0"))

        // Once flight progresses past takeoff (e.g. > 0.20) while still far from target,
        // destination rows are pre-mounted & kept mounted offscreen (never recycled back before landing).
        let deadline = Date(timeIntervalSinceNow: 0.6)
        var observedPreMountedDestination = false
        while scroller.isProgrammaticJumpInFlight && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
            if scroller.easedScrollProgress >= 0.06 && scroller.isEasedJumpFlightFarFromTarget {
                if controller.mountedCell(forRowKey: "turn-0") != nil {
                    observedPreMountedDestination = true
                }
            }
            if !scroller.isEasedJumpFlightFarFromTarget && observedPreMountedDestination {
                break
            }
        }
        XCTAssertTrue(observedPreMountedDestination, "Destination cell should stay pre-mounted before final approach")

        let expectedLandingY = targetY ?? 0
        let settleDeadline = Date(timeIntervalSinceNow: 0.8)
        while abs((scroller.currentTopOffsetY() ?? 999) - expectedLandingY) > 1.5 && Date() < settleDeadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
        }
        XCTAssertEqual(scroller.currentTopOffsetY() ?? 999, expectedLandingY, accuracy: 2.0)
        XCTAssertEqual(controller.placeholderCountForTesting, 0)

        scroller.finishProgrammaticTimelineJump(generation: gen)
        scroller.stop()
        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    @MainActor
    func testPostStreamGraceClearsAutoChaseAndReleasesTransientFloorWithoutStall() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let controller = AlmaVirtualTimelineController()
        let scroller = TimelineDampedScroller()
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 600)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)
        window.orderBack(nil)
        scroller.onPostStreamGraceExpired = { [weak controller] in
            controller?.beginSmoothFloorReleaseIfNeeded()
        }

        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 640,
            leadingInset: 20,
            trailingInset: 20,
            columnOriginX: 20,
            contentWidth: 600,
            topPadding: 14,
            bottomSpacerHeight: 80
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 600,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            liquidGlassEnabled: false,
            coalescedProse: true,
            animationsPaused: false
        )

        let threadID = UUID()
        let turnID = UUID()
        let actModel = DynamicActivityHeightModel()
        actModel.height = 380

        func makeRows(tailH: CGFloat, sig: Int) -> [AlmaVirtualTimelineController.RowDescriptor] {
            var list: [AlmaVirtualTimelineController.RowDescriptor] = (0..<5).map { idx in
                AlmaVirtualTimelineController.RowDescriptor(
                    layoutInput: AlmaVirtualRowLayoutInput(
                        rowKey: "hist-\(idx)",
                        turnID: UUID(),
                        scrollUUID: nil,
                        bucket: .markdown,
                        topSpacing: idx == 0 ? 0 : 12,
                        estimatedHeight: 160
                    ),
                    contentSignature: 1,
                    buildView: { AnyView(Color.clear.frame(height: 160)) }
                )
            }
            list.append(AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "act-\(turnID.uuidString)",
                    turnID: turnID,
                    scrollUUID: nil,
                    bucket: .activity,
                    topSpacing: 12,
                    estimatedHeight: actModel.height
                ),
                contentSignature: 1,
                buildView: { AnyView(TimelineAutoCollapseBoxView(model: actModel)) }
            ))
            list.append(AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "tail-\(turnID.uuidString)",
                    turnID: turnID,
                    scrollUUID: nil,
                    bucket: .markdown,
                    topSpacing: 10,
                    estimatedHeight: tailH
                ),
                contentSignature: sig,
                buildView: { AnyView(Color.clear.frame(height: tailH)) }
            ))
            return list
        }

        controller.applyUpdate(threadID: threadID, rows: makeRows(tailH: 180, sig: 1), geometry: geom, env: env)
        scroller.snapToBottom()
        scroller.isAutoChaseBottomOnResizeEnabled = true
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))

        // 1. Auto-collapse during streaming adds transientBottomPadding to hold viewport anchor.
        controller.collapseCoordinator.noteWillCollapse(
            clusterID: "act-cluster",
            rowKey: "act-\(turnID.uuidString)",
            headerLocalMinY: 0,
            isUserInitiated: false
        )
        actModel.height = 36
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
        XCTAssertGreaterThan(controller.layoutModel.transientBottomPadding, 20)

        // 2. Post-stream grace expires -> must clear auto-chase and smoothly release floor to 0.
        scroller.beginPostStreamGrace(duration: 0.06)
        let releaseDeadline = Date(timeIntervalSinceNow: 0.65)
        while controller.layoutModel.transientBottomPadding > 0.5 && Date() < releaseDeadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
        }
        XCTAssertFalse(scroller.isPostStreamGraceActive)
        XCTAssertFalse(scroller.isAutoChaseBottomOnResizeEnabled)
        XCTAssertEqual(controller.layoutModel.transientBottomPadding, 0, accuracy: 0.5)

        // 3. Even if a non-user auto-collapse occurs AFTER postStreamGrace already expired,
        //    the temporary floor must still smoothly drain back to 0 instead of staying stuck.
        actModel.height = 240
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        scroller.snapToBottom()
        controller.collapseCoordinator.noteWillCollapse(
            clusterID: "act-cluster",
            rowKey: "act-\(turnID.uuidString)",
            headerLocalMinY: 0,
            isUserInitiated: false
        )
        actModel.height = 36
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        XCTAssertGreaterThan(controller.layoutModel.transientBottomPadding, 20)
        let lateDeadline = Date(timeIntervalSinceNow: 0.75)
        while controller.layoutModel.transientBottomPadding > 0.5 && Date() < lateDeadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.015))
        }
        XCTAssertEqual(controller.layoutModel.transientBottomPadding, 0, accuracy: 0.5)

        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    @MainActor
    func testContinuingSendInFinishedThreadNeverPushesUserMessageOffscreenWithWaitingRowAtLineOne() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let controller = AlmaVirtualTimelineController()
        let scroller = TimelineDampedScroller()
        controller.dampedScroller = scroller
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 600)
        window.contentView = controller.scrollView
        scroller.attach(to: controller.scrollView)
        window.orderBack(nil)

        let geom = AlmaVirtualTimelineController.ColumnGeometry(
            viewportWidth: 640,
            leadingInset: 20,
            trailingInset: 20,
            columnOriginX: 20,
            contentWidth: 600,
            topPadding: 14,
            bottomSpacerHeight: 160
        )
        let env = AlmaVirtualCellEnvironmentSnapshot(
            colorScheme: .dark,
            markdownMaxWidth: 600,
            timelineViewportHeight: 600,
            useFlatConversation: true,
            useFlatSurface: true,
            liquidGlassEnabled: false,
            coalescedProse: true,
            animationsPaused: false
        )

        let threadID = UUID()
        var baseRows: [AlmaVirtualTimelineController.RowDescriptor] = (0..<6).map { idx in
            AlmaVirtualTimelineController.RowDescriptor(
                layoutInput: AlmaVirtualRowLayoutInput(
                    rowKey: "prev-\(idx)",
                    turnID: UUID(),
                    scrollUUID: nil,
                    bucket: .markdown,
                    topSpacing: idx == 0 ? 0 : 12,
                    estimatedHeight: 180
                ),
                contentSignature: 1,
                buildView: { AnyView(Color.clear.frame(height: 180)) }
            )
        }
        controller.applyUpdate(threadID: threadID, rows: baseRows, geometry: geom, env: env)
        scroller.snapToBottom()

        // Simulate clearing a tall multiline composer draft just as Send appends user bubble + "Analyzing..." row
        // where estimated bubble/waiting heights shrink slightly upon measurement.
        controller.updateBottomSpacerHeight(420)
        scroller.snapToBottom()
        controller.updateBottomSpacerHeight(160, preserveFloorOnShrink: true)

        let newTurnID = UUID()
        let userRowKey = "hdr-\(newTurnID.uuidString)"
        let waitRowKey = "wait-\(newTurnID.uuidString)"
        baseRows.append(AlmaVirtualTimelineController.RowDescriptor(
            layoutInput: AlmaVirtualRowLayoutInput(
                rowKey: userRowKey,
                turnID: newTurnID,
                scrollUUID: newTurnID,
                bucket: .turnHeader,
                topSpacing: 18,
                estimatedHeight: 84
            ),
            contentSignature: 1,
            buildView: { AnyView(Color.clear.frame(height: 48)) }
        ))
        baseRows.append(AlmaVirtualTimelineController.RowDescriptor(
            layoutInput: AlmaVirtualRowLayoutInput(
                rowKey: waitRowKey,
                turnID: newTurnID,
                scrollUUID: nil,
                bucket: .activity,
                topSpacing: 14,
                estimatedHeight: 40
            ),
            contentSignature: 1,
            buildView: { AnyView(Color.clear.frame(height: 32)) }
        ))

        controller.applyUpdate(threadID: threadID, rows: baseRows, geometry: geom, env: env)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))

        let originY = controller.scrollView.contentView.bounds.origin.y
        let userIdx = controller.layoutModel.rowIndex(forRowKey: userRowKey)!
        let userTopY = controller.layoutModel.topOffset(forRowIndex: userIdx)!
        XCTAssertGreaterThanOrEqual(
            userTopY,
            originY - 0.5,
            "User message bubble must never be pushed off the top of the screen leaving Analyzing row at line 1"
        )

        controller.clearForReuseOrDismantle()
        scroller.detach()
        window.close()
    }

    @MainActor
    func testWebTimelineHTMLBuilderAndControllerIncrementalPatch() {
        let turnID = UUID()
        let turn = AgentTurnRecord(
            id: turnID,
            userMessage: "Explain the diff and check `Sources/Dif/UI/Theme.swift`",
            items: [
                AgentTurnItem(id: UUID(), kind: .thinking(text: "Inspecting layout", isStreaming: false, durationSeconds: 2.0)),
                AgentTurnItem(id: UUID(), kind: .toolCall(
                    id: "call-1",
                    title: "Read Theme.swift",
                    kind: "read",
                    input: "Sources/Dif/UI/Theme.swift",
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: nil,
                    durationMs: 12
                )),
                AgentTurnItem(id: UUID(), kind: .markdown(text: "## Summary\n\nAll **checks** passed.")),
            ],
            assistantMarkdown: "## Summary\n\nAll **checks** passed.",
            status: .completed,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_008),
            changedFiles: [
                TurnChangedFile(path: "Sources/Dif/UI/Theme.swift", statusCode: "M", additions: 5, deletions: 2),
            ]
        )

        let rowStateStore = AlmaTimelineRowStateStore()
        let pillHost = AlmaSelectionPillHost()
        let typo = MarkdownTypographyStyle.current()
        let rows: [AlmaWebTimelineRow] = [
            AlmaWebTimelineRow(
                rowKey: "earlier-1",
                turnID: UUID(),
                scrollUUID: nil,
                topSpacing: 0,
                contentSignature: 1,
                kind: .earlierBanner(threadID: UUID(), hiddenOlderCount: 4, totalTurns: 10, batchCount: 4)
            ),
            AlmaWebTimelineRow(
                rowKey: "hdr-\(turnID.uuidString)",
                turnID: turnID,
                scrollUUID: turnID,
                topSpacing: 18,
                contentSignature: 2,
                kind: .turnHeader(turn: turn, turnNumber: 1, handover: nil, isHighlighted: false)
            ),
            AlmaWebTimelineRow(
                rowKey: "blk-act-\(turnID.uuidString)",
                turnID: turnID,
                scrollUUID: nil,
                topSpacing: 14,
                contentSignature: 3,
                kind: .block(
                    turnID: turnID,
                    block: .activityCluster(
                        id: "act-1",
                        steps: [.toolCall(AlmaTimelineSegment.ToolCallEntry(
                            itemID: UUID(),
                            callID: "call-1",
                            title: "Read Theme.swift",
                            kind: "read",
                            input: "Sources/Dif/UI/Theme.swift",
                            output: "ok",
                            status: .outputAvailable
                        ))],
                        activeThinkingIDs: [],
                        isTrailingLive: false,
                        hasFormalReplyAfter: true
                    ),
                    isTurnActive: false,
                    thinkingDurationSeconds: 2.0,
                    subagentActivities: [:],
                    isHighlighted: false
                )
            ),
            AlmaWebTimelineRow(
                rowKey: "blk-md-\(turnID.uuidString)",
                turnID: turnID,
                scrollUUID: turnID,
                topSpacing: 10,
                contentSignature: 4,
                kind: .fallbackMarkdown(turnID: turnID, markdown: turn.assistantMarkdown, isTurnActive: false, isHighlighted: true)
            ),
            AlmaWebTimelineRow(
                rowKey: "ftr-\(turnID.uuidString)",
                turnID: turnID,
                scrollUUID: nil,
                topSpacing: 10,
                contentSignature: 5,
                kind: .assistantFooter(turn: turn, turnNumber: 1, hasReplyContent: true, showInlineTrace: false, isChangedFilesExpanded: true)
            ),
        ]

        let headerHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            rows[1],
            repoRootPath: "/tmp/repo",
            toolDisclosureMode: .collapsed,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: rowStateStore,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(headerHTML.contains("tl-user-bubble"))
        XCTAssertTrue(headerHTML.contains("Explain the diff"))

        let mdHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            rows[3],
            repoRootPath: "/tmp/repo",
            toolDisclosureMode: .collapsed,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: rowStateStore,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(mdHTML.contains("tl-highlighted"))
        XCTAssertTrue(mdHTML.contains("<h2 id=\"summary\">"))

        let footerHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            rows[4],
            repoRootPath: "/tmp/repo",
            toolDisclosureMode: .collapsed,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: rowStateStore,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(footerHTML.contains("tl-files-pill"))
        XCTAssertTrue(footerHTML.contains("Theme.swift"))

        let mermaidThemeDark = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: false)
        let mermaidThemeLight = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: false, typography: typo, liquidGlassEnabled: false)
        XCTAssertTrue(mermaidThemeDark.contains("--dif-mermaid-bg:"))
        XCTAssertTrue(mermaidThemeDark.contains("--dif-mermaid-node:"))
        XCTAssertTrue(mermaidThemeLight.contains("--dif-mermaid-border:"))

        let liveThinkRow = AlmaWebTimelineRow(
            rowKey: "live-think-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: turnID,
            topSpacing: 6,
            contentSignature: 99,
            kind: .fallbackThinking(
                turnID: turnID,
                text: "Reasoning stream",
                durationSeconds: nil,
                isTurnActive: true,
                isTrailingLive: true,
                hasFormalReplyAfter: false
            )
        )
        let liveThinkHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            liveThinkRow,
            repoRootPath: "/tmp/repo",
            toolDisclosureMode: .collapsed,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: rowStateStore,
            expandedChangedFilesAll: false
        )
        XCTAssertNotNil(AlmaWebAssetSchemeHandler.renderSFSymbolPNG(name: "brain", pointSize: 12.5, weightName: "semibold"))
        XCTAssertTrue(AlmaWebAssetSchemeHandler.symbolMaskStylesheetCSS().contains("data:image/png;base64,"))
        XCTAssertTrue(liveThinkHTML.contains("sf-i-brain-semibold"))
        XCTAssertFalse(liveThinkHTML.contains("tl-think-spacer"))
        XCTAssertTrue(liveThinkHTML.contains("tl-think-visible"))
        XCTAssertTrue(liveThinkHTML.contains("data-orb-mode=\"rubik\""))
        XCTAssertTrue(liveThinkHTML.contains("data-orb-mode=\"dotSphere\""))
        XCTAssertTrue(liveThinkHTML.contains("tl-activity-body"))

        let webController = AlmaWebTimelineController()
        let geom = AlmaWebTimelineGeometry(
            viewportWidth: 840,
            columnOriginX: 40,
            contentWidth: 720,
            topPadding: 14,
            bottomSpacerHeight: 80,
            scrollerBottomInset: 60
        )
        let thread = AgentThreadRecord(id: UUID(), title: "Web Timeline Test", turns: [turn])
        webController.apply(
            thread: thread,
            rows: rows,
            geometry: geom,
            colorScheme: .dark,
            typography: typo,
            liquidGlassEnabled: false,
            repoRootPath: "/tmp/repo",
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            initialPlacement: .bottom,
            rowStateStore: rowStateStore,
            selectionPillHost: pillHost,
            snapToBottomToken: 0,
            sendScrollToken: 0,
            clearSelectionToken: 0
        )
        webController.scrollToTurn(targetID: turnID, animated: true, centerInViewport: false, flashHighlight: true)
        webController.scrollToTopAfterPatch(animated: true)
        webController.webView.performKeyboardScroll(.jumpToTop)
        webController.webView.performKeyboardScroll(.jumpToBottom)
        XCTAssertTrue(AlmaWebThemeCSS.sharedMarkdownCSS.contains("html.dif-jumping body"))
        XCTAssertFalse(AlmaWebThemeCSS.sharedMarkdownCSS.contains("html.dif-jumping *"))
        webController.clearForReuseOrDismantle()
    }

    @MainActor
    func testWebTimelineCitationAnnotationSurvivesBlurAndTraceAnchorRectConversion() {
        let controller = AlmaWebTimelineController()
        let pillHost = AlmaSelectionPillHost()
        controller.selectionPillHost = pillHost
        controller.selectionCoordinator.pillHostController = pillHost
        controller.selectionCoordinator.onCiteSelection = { _, _, _, _ in }

        controller.handleSelectionBridgePayload([
            "text": "Selected conclusion excerpt",
            "rect": ["x": 120.0, "y": 240.0, "width": 180.0, "height": 22.0]
        ])
        XCTAssertEqual(controller.selectionCoordinator.selectedText, "Selected conclusion excerpt")
        XCTAssertFalse(controller.selectionCoordinator.isAnnotatingCitation)

        var annotationStates: [Bool] = []
        let prevHandler = controller.selectionCoordinator.onExternalAnnotationStateChanged
        controller.selectionCoordinator.onExternalAnnotationStateChanged = { active in
            annotationStates.append(active)
            prevHandler?(active)
        }

        controller.selectionCoordinator.triggerAsk()
        XCTAssertTrue(controller.selectionCoordinator.isAnnotatingCitation)
        XCTAssertEqual(annotationStates, [true])

        // Empty selectionchange emitted when WebKit loses focus to the annotation editor must not dismiss it.
        controller.handleSelectionBridgePayload(["text": ""])
        XCTAssertTrue(controller.selectionCoordinator.isAnnotatingCitation)
        XCTAssertEqual(controller.selectionCoordinator.selectedText, "Selected conclusion excerpt")

        // Cancelling annotation restores normal selection clearing and clears highlight state.
        controller.selectionCoordinator.clearSelection()
        XCTAssertFalse(controller.selectionCoordinator.isAnnotatingCitation)
        XCTAssertEqual(controller.selectionCoordinator.selectedText, "")
        XCTAssertEqual(annotationStates, [true, false])

        controller.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let converted = controller.anchorRectFromBody([
            "x": 512.0,
            "rectTop": 48.0,
            "rectWidth": 22.0,
            "rectHeight": 20.0
        ])
        XCTAssertNotNil(converted)
        XCTAssertEqual(converted?.origin.x ?? -1, 512.0, accuracy: 0.01)
        XCTAssertEqual(converted?.origin.y ?? -1, 48.0, accuracy: 0.01)
        XCTAssertEqual(converted?.size.width ?? -1, 22.0, accuracy: 0.01)
        XCTAssertEqual(converted?.size.height ?? -1, 20.0, accuracy: 0.01)
        controller.clearForReuseOrDismantle()
    }

    @MainActor
    func testWebTimelineManualCollapseUsesHalfDurationWithSameCurve() {
        let html = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(html.contains("transition: height 0.17s cubic-bezier(0.42, 0.0, 0.18, 1.0), opacity 0.125s cubic-bezier(0.42, 0.0, 0.2, 1.0);"))
        XCTAssertTrue(html.contains("transition: transform 0.1s cubic-bezier(0.22, 1, 0.36, 1), opacity 0.075s ease;"))
        XCTAssertTrue(html.contains("transition: transform 0.1s cubic-bezier(0.22, 1, 0.36, 1), opacity 0.07s ease;"))
        XCTAssertTrue(html.contains("transition: transform 0.12s cubic-bezier(0.42, 0.0, 0.18, 1.0);"))
        XCTAssertTrue(html.contains("const omega = isManual ? 16.4 : 8.2;"))
        XCTAssertTrue(html.contains("animateCollapseBox(body, isOpen, prevH, 'cluster:' + cid, true);"))
        XCTAssertTrue(html.contains("animateCollapseBox(collapse, nowOpen, prevH, 'tool:' + rowId, true);"))
        XCTAssertTrue(html.contains("animateCollapseBox(box, nowExpanded, prevH, 'prompt:' + key, true);"))
        XCTAssertTrue(html.contains("animateCollapseBox(collapse, nowOpen, prevH, 'files:' + turnID, true);"))
        XCTAssertTrue(html.contains(".tl-files-collapse"))
        XCTAssertTrue(html.contains("activeCollapseSprings.size === 0"))
    }

    @MainActor
    func testWebTimelineChangedFilesCollapseContainerPreservedAcrossCollapsedAndExpandedStates() {
        let turnID = UUID()
        let turn = AgentTurnRecord(
            id: turnID,
            userMessage: "Update files",
            assistantMarkdown: "Updated",
            status: .completed,
            startedAt: Date(timeIntervalSince1970: 100),
            finishedAt: Date(timeIntervalSince1970: 105),
            changedFiles: [
                TurnChangedFile(path: "/tmp/repo/Sources/A.swift", statusCode: "M", additions: 3, deletions: 1)
            ]
        )
        let typo = MarkdownTypographyStyle.current()
        let rowStateStore = AlmaTimelineRowStateStore()

        let collapsedRow = AlmaWebTimelineRow(
            rowKey: "ftr-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 1,
            kind: .assistantFooter(
                turn: turn,
                turnNumber: 1,
                hasReplyContent: true,
                showInlineTrace: false,
                isChangedFilesExpanded: false
            )
        )
        let collapsedHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            collapsedRow,
            repoRootPath: "/tmp/repo",
            toolDisclosureMode: .collapsed,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: rowStateStore,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(collapsedHTML.contains("class=\"tl-assistant-footer\""))
        XCTAssertFalse(collapsedHTML.contains("class=\"tl-assistant-footer open\""))
        XCTAssertTrue(collapsedHTML.contains("tl-files-collapse"))
        XCTAssertTrue(collapsedHTML.contains("tl-changed-grid-wrap"))
        XCTAssertTrue(collapsedHTML.contains("A.swift"))

        let expandedRow = AlmaWebTimelineRow(
            rowKey: "ftr-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 2,
            kind: .assistantFooter(
                turn: turn,
                turnNumber: 1,
                hasReplyContent: true,
                showInlineTrace: false,
                isChangedFilesExpanded: true
            )
        )
        let expandedHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            expandedRow,
            repoRootPath: "/tmp/repo",
            toolDisclosureMode: .collapsed,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: rowStateStore,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(expandedHTML.contains("class=\"tl-assistant-footer open\""))
        XCTAssertTrue(expandedHTML.contains("tl-files-collapse"))
        XCTAssertTrue(expandedHTML.contains("tl-arrow open"))
    }

    @MainActor
    func testTimelineEscapeFocusToggleGuardsAndSessionContentResponderCheck() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let anchor = NSView(frame: .zero)
        let webContainer = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let webContent = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        webContainer.addSubview(webContent)

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let docView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        let readOnlyTV = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        readOnlyTV.isEditable = false
        docView.addSubview(readOnlyTV)
        scrollView.documentView = docView

        let editableTV = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        editableTV.isEditable = true
        let outsideView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        root.addSubview(anchor)
        root.addSubview(webContainer)
        root.addSubview(scrollView)
        root.addSubview(editableTV)
        root.addSubview(outsideView)

        XCTAssertTrue(
            AgentTimelineScrollView.isResponderInSessionContent(
                anchor,
                focusAnchorView: anchor,
                webContainerView: webContainer,
                scrollView: scrollView
            )
        )
        XCTAssertTrue(
            AgentTimelineScrollView.isResponderInSessionContent(
                webContent,
                focusAnchorView: anchor,
                webContainerView: webContainer,
                scrollView: scrollView
            )
        )
        XCTAssertTrue(
            AgentTimelineScrollView.isResponderInSessionContent(
                readOnlyTV,
                focusAnchorView: anchor,
                webContainerView: webContainer,
                scrollView: scrollView
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.isResponderInSessionContent(
                editableTV,
                focusAnchorView: anchor,
                webContainerView: webContainer,
                scrollView: scrollView
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.isResponderInSessionContent(
                outsideView,
                focusAnchorView: anchor,
                webContainerView: webContainer,
                scrollView: scrollView
            )
        )

        XCTAssertTrue(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 53,
                charactersIgnoringModifiers: nil,
                modifierFlags: [],
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertTrue(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 34,
                charactersIgnoringModifiers: "i",
                modifierFlags: [],
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertTrue(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 34,
                charactersIgnoringModifiers: "i",
                modifierFlags: [],
                hasMarkedText: false,
                hasActiveSelection: true,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 34,
                charactersIgnoringModifiers: "I",
                modifierFlags: .shift,
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 34,
                charactersIgnoringModifiers: "i",
                modifierFlags: .command,
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 34,
                charactersIgnoringModifiers: "i",
                modifierFlags: [],
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: true,
                isResponderInSessionContent: false,
                hasComposer: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 53,
                charactersIgnoringModifiers: nil,
                modifierFlags: .command,
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 53,
                charactersIgnoringModifiers: nil,
                modifierFlags: [],
                hasMarkedText: true,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 53,
                charactersIgnoringModifiers: nil,
                modifierFlags: [],
                hasMarkedText: false,
                hasActiveSelection: true,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 53,
                charactersIgnoringModifiers: nil,
                modifierFlags: [],
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: true,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 53,
                charactersIgnoringModifiers: nil,
                modifierFlags: [],
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: false
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldToggleFocusToComposer(
                keyCode: 36,
                charactersIgnoringModifiers: "\r",
                modifierFlags: [],
                hasMarkedText: false,
                hasActiveSelection: false,
                hasActiveOverlay: false,
                hasAttachedSheet: false,
                isEditableTextResponder: false,
                isResponderInSessionContent: true,
                hasComposer: true
            )
        )
    }

    func testMinimapLastMarkerTargetsUserBubbleScrollID() {
        let firstTurn = AgentTurnRecord(
            userMessage: "First question",
            assistantMarkdown: "First answer",
            status: .completed
        )
        let steerItemID = UUID()
        let lastTurn = AgentTurnRecord(
            userMessage: "Second question",
            items: [
                AgentTurnItem(id: UUID(), kind: .markdown(text: "Initial part")),
                AgentTurnItem(id: steerItemID, kind: .userSteerMessage(text: "Steer follow-up", fullPrompt: nil, attachments: [], timestamp: Date())),
                AgentTurnItem(id: UUID(), kind: .markdown(text: "Final long answer")),
            ],
            assistantMarkdown: "Final long answer",
            status: .completed
        )
        let markers = MinimapTickLayout.markers(for: [firstTurn, lastTurn])
        XCTAssertEqual(markers.count, 3)
        XCTAssertEqual(markers[0].scrollTargetID, firstTurn.id)
        XCTAssertEqual(markers[1].scrollTargetID, lastTurn.id)
        XCTAssertEqual(markers[2].scrollTargetID, steerItemID)

        let simpleLastMarkers = MinimapTickLayout.markers(for: [firstTurn])
        XCTAssertEqual(simpleLastMarkers.count, 1)
        XCTAssertEqual(simpleLastMarkers[0].scrollTargetID, firstTurn.id)
    }

    func testAdjacentTimelineNodeStepResolutionForShiftJK() {
        XCTAssertNil(
            AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
                currentActiveIndex: nil,
                markerCount: 0,
                action: .nextTimelineNode
            )
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
                currentActiveIndex: nil,
                markerCount: 4,
                action: .nextTimelineNode
            ),
            0
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
                currentActiveIndex: nil,
                markerCount: 4,
                action: .previousTimelineNode
            ),
            3
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
                currentActiveIndex: 1,
                markerCount: 4,
                action: .nextTimelineNode
            ),
            2
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
                currentActiveIndex: 3,
                markerCount: 4,
                action: .nextTimelineNode
            ),
            3
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
                currentActiveIndex: 1,
                markerCount: 4,
                action: .previousTimelineNode
            ),
            0
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
                currentActiveIndex: 0,
                markerCount: 4,
                action: .previousTimelineNode
            ),
            0
        )
        XCTAssertNil(
            AgentTimelineScrollView.resolvedAdjacentTimelineMarkerIndex(
                currentActiveIndex: 1,
                markerCount: 4,
                action: .lineDown
            )
        )
    }

    @MainActor
    func testResolvedMarkerIndexPrefersScrollTargetIDOverSharedTurnIDAndShellTargetsBubble() {
        let sharedTurnID = UUID()
        let steer1ID = UUID()
        let steer2ID = UUID()
        let turn = AgentTurnRecord(
            id: sharedTurnID,
            userMessage: "Initial prompt",
            items: [
                AgentTurnItem(id: UUID(), kind: .markdown(text: "Initial reply")),
                AgentTurnItem(id: steer1ID, kind: .userSteerMessage(text: "First close bubble", fullPrompt: nil, attachments: [], timestamp: Date())),
                AgentTurnItem(id: UUID(), kind: .markdown(text: "Short middle reply")),
                AgentTurnItem(id: steer2ID, kind: .userSteerMessage(text: "Second close bubble", fullPrompt: nil, attachments: [], timestamp: Date())),
                AgentTurnItem(id: UUID(), kind: .markdown(text: "Final reply")),
            ],
            assistantMarkdown: "Final reply",
            status: .completed
        )
        let markers = MinimapTickLayout.markers(for: [turn])
        XCTAssertEqual(markers.count, 3)
        XCTAssertEqual(AgentTimelineScrollView.resolvedMarkerIndex(forActiveID: sharedTurnID, in: markers), 0)
        XCTAssertEqual(AgentTimelineScrollView.resolvedMarkerIndex(forActiveID: steer1ID, in: markers), 1)
        XCTAssertEqual(AgentTimelineScrollView.resolvedMarkerIndex(forActiveID: steer2ID, in: markers), 2)
        XCTAssertNil(AgentTimelineScrollView.resolvedMarkerIndex(forActiveID: UUID(), in: markers))

        let html = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(html.contains("function resolveSegmentMarkerID(rowIdx, turnID)"))
        XCTAssertTrue(html.contains("const flashEl = el.querySelector('.tl-user-bubble') || el;"))
    }

    @MainActor
    func testWebTimelineShellSupportsToolBarGrowAndMultiToolFoldAnimations() {
        let html = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(html.contains("function animateGrowElement(box, growKey, opts)"))
        XCTAssertTrue(html.contains("omega = (maxScrollForGrow > 0.5 && !userDetached) ? 13.0 : 22.0"))
        XCTAssertTrue(html.contains("removedFoldableHeightByTurn"))
        XCTAssertTrue(html.contains("prevUncollapsiblePanelH"))
        XCTAssertTrue(html.contains("'grow-row:' + u.key"))
        XCTAssertTrue(html.contains("'grow-ptool:' + pid"))
        XCTAssertTrue(html.contains("'grow-trow:' + tid"))
        XCTAssertTrue(html.contains("'grow-sub:' + sid"))
        XCTAssertTrue(html.contains(".tl-subagent-card.standalone"))
        XCTAssertTrue(html.contains("overflow-anchor: none;"))
        XCTAssertTrue(html.contains("shouldAnchorScroll"))
        XCTAssertTrue(html.contains("hasPrependedRows"))
        XCTAssertTrue(html.contains("applyGrowBoxMetrics"))
        XCTAssertTrue(html.contains("backdrop-filter: none !important;"))
        XCTAssertTrue(html.contains(".tl-p-tool-well.animating"))
        XCTAssertTrue(html.contains(".tl-p-tool-item.animating"))
        XCTAssertTrue(html.contains("Number.isFinite(rawPT)"))
        XCTAssertTrue(html.contains("st.curH <= st.targetH + 0.5"))
        XCTAssertTrue(html.contains("spacerAnimState"))
        XCTAssertTrue(html.contains("evalAlmaEaseOut"))
    }

    @MainActor
    func testWebTimelineControllerSpacerAnimationAndGeometryThrottleBehavior() {
        let controller = AlmaWebTimelineController()
        let threadID = UUID()
        let thread = AgentThreadRecord(id: threadID, title: "Spacer & Throttle Test", turns: [])
        let typo = MarkdownTypographyStyle.current()
        let rowStateStore = AlmaTimelineRowStateStore()
        let pillHost = AlmaSelectionPillHost()

        let geom1 = AlmaWebTimelineGeometry(
            viewportWidth: 800,
            columnOriginX: 40,
            contentWidth: 720,
            topPadding: 14,
            bottomSpacerHeight: 80,
            scrollerBottomInset: 40,
            bottomInsetAnimationToken: 0,
            bottomInsetAnimationDurationMs: 0
        )
        controller.apply(
            thread: thread,
            rows: [],
            geometry: geom1,
            colorScheme: .dark,
            typography: typo,
            liquidGlassEnabled: false,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            initialPlacement: .bottom,
            rowStateStore: rowStateStore,
            selectionPillHost: pillHost,
            snapToBottomToken: 0,
            sendScrollToken: 0,
            clearSelectionToken: 0
        )

        // Rapid animated bottom inset change bypasses throttle and carries finite duration.
        let geom2 = AlmaWebTimelineGeometry(
            viewportWidth: 800,
            columnOriginX: 40,
            contentWidth: 720,
            topPadding: 14,
            bottomSpacerHeight: 140,
            scrollerBottomInset: 100,
            bottomInsetAnimationToken: 1,
            bottomInsetAnimationDurationMs: 200
        )
        controller.apply(
            thread: thread,
            rows: [],
            geometry: geom2,
            colorScheme: .dark,
            typography: typo,
            liquidGlassEnabled: false,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            initialPlacement: .bottom,
            rowStateStore: rowStateStore,
            selectionPillHost: pillHost,
            snapToBottomToken: 0,
            sendScrollToken: 0,
            clearSelectionToken: 0
        )
        XCTAssertEqual(controller.activeGeometry.bottomInsetAnimationToken, 1)
        XCTAssertEqual(controller.activeGeometry.bottomSpacerHeight, 140)
        controller.clearForReuseOrDismantle()
    }

    @MainActor
    func testWebTimelineShellSupportsCollapseAnchoringAndInPlaceUserSendEntry() {
        let html = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(html.contains("<div id=\"dif-tl-collapse-floor\"></div>"))
        XCTAssertTrue(html.contains("function planCollapseAnchorForBox("))
        XCTAssertTrue(html.contains("function applyCollapseAnchorProgress("))
        XCTAssertTrue(html.contains("function consumeCollapseFloorForGrowth("))
        XCTAssertTrue(html.contains("function reclaimExcessCollapseFloor("))
        XCTAssertTrue(html.contains("function remainingActiveCollapseShrink("))
        XCTAssertTrue(html.contains("@keyframes tlUserBubbleFloatIn"))
        XCTAssertTrue(html.contains("@keyframes tlUserBubbleSheen"))
        XCTAssertTrue(html.contains("@keyframes tlUserBubbleHandoffRise"))
        XCTAssertTrue(html.contains("@keyframes tlUserBubbleCondense"))
        XCTAssertTrue(html.contains("@keyframes tlUserBubbleCondenseGlow"))
        XCTAssertTrue(html.contains("@keyframes tlUserBubbleMinimalFade"))
        XCTAssertTrue(html.contains(".tl-user-wrap.tl-user-enter-float .tl-user-bubble"))
        XCTAssertTrue(html.contains(".tl-user-wrap.tl-user-enter-handoff .tl-user-bubble"))
        XCTAssertTrue(html.contains(".tl-user-wrap.tl-user-enter-condense .tl-user-bubble"))
        XCTAssertTrue(html.contains(".tl-user-wrap.tl-user-enter-condense .tl-user-bubble::after"))
        XCTAssertTrue(html.contains(".tl-user-wrap.tl-user-enter-minimal .tl-user-bubble"))
        XCTAssertFalse(html.contains("var(--dif-glass-shadow);\n            }\n            65%"))
        XCTAssertTrue(html.contains("function triggerUserBubbleEntry(turnID, entryClass)"))
        XCTAssertTrue(html.contains("patch.animateUserEntryIDs"))
        XCTAssertTrue(html.contains("patch.animateUserEntryClass"))
        XCTAssertEqual(AlmaWebTimelineController.webUserEntryClass(for: .floatSheen), "tl-user-enter-float")
        XCTAssertEqual(AlmaWebTimelineController.webUserEntryClass(for: .handoffPush), "tl-user-enter-handoff")
        XCTAssertEqual(AlmaWebTimelineController.webUserEntryClass(for: .pulseCondense), "tl-user-enter-condense")
        XCTAssertEqual(AlmaWebTimelineController.webUserEntryClass(for: .minimalFade), "tl-user-enter-minimal")
        XCTAssertNil(AlmaWebTimelineController.webUserEntryClass(for: .off))
        XCTAssertTrue(AlmaWebTimelineController.isGeometryOnlyPatch(
            threadChanged: false,
            themeChanged: false,
            orderChanged: false,
            upsertsEmpty: true,
            removalsEmpty: true,
            hasInitialPlacement: false,
            hasPostPatchScroll: false,
            hasActiveUserEntry: false,
            geometryChanged: true
        ))
        XCTAssertFalse(AlmaWebTimelineController.isGeometryOnlyPatch(
            threadChanged: false,
            themeChanged: false,
            orderChanged: false,
            upsertsEmpty: true,
            removalsEmpty: true,
            hasInitialPlacement: false,
            hasPostPatchScroll: false,
            hasActiveUserEntry: true,
            geometryChanged: true
        ))
        XCTAssertFalse(html.contains(".tl-user-wrap.tl-flight-hidden"))
        XCTAssertFalse(html.contains(".tl-row.tl-send-pending-row"))
        XCTAssertFalse(html.contains("sendFlightTargetReady"))
        XCTAssertFalse(html.contains("sendFlightCancelled"))
        XCTAssertTrue(AlmaWKWebView.smoothScrollScriptSourceForTesting.contains("options.durationMs"))
    }

    @MainActor
    func testWebTimelineShellStabilizesCompletionFooterTransitionWithoutUpwardJump() {
        let html = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(html.contains(".tl-assistant-footer {\n            display: flex;\n            flex-direction: column;\n            padding-top: 0;"))
        XCTAssertTrue(html.contains(".tl-footer-bar {\n            display: flex;\n            align-items: center;\n            min-height: 22px;"))
        XCTAssertTrue(html.contains("function findLastNonFooterContentRow()"))
        XCTAssertTrue(html.contains("shouldSkipCompletionFooterChase"))
        XCTAssertTrue(html.contains("scrollerBottomInset: patch.geometry.scrollerBottomInset || 0"))
    }

    @MainActor
    func testWebTimelineShellPreservesCollapseAnchorAcrossSteerSendAndMultiFoldUpdates() {
        let html = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(html.contains("preserveCollapseAnchor"))
        XCTAssertTrue(html.contains("hasScrollClampGuard"))
        XCTAssertTrue(html.contains("removedFoldableRunsByTurn"))
        XCTAssertTrue(html.contains("function measureRemovedFoldableBodyH("))
        XCTAssertTrue(html.contains("prevPanelOutputHeights"))
        XCTAssertTrue(html.contains("if (userDetached && strictBottomNow && collapseFloorH <= 0.25 && now > programmaticScrollUntil)"))
        XCTAssertTrue(html.contains("extraRemovedFoldH"))
        XCTAssertTrue(html.contains("hostRowKey: hostRowKey"))
        XCTAssertTrue(html.contains("newFoldFirstIDsByTurn"))
        XCTAssertTrue(html.contains("st.box && st.box.isConnected"))
        XCTAssertTrue(html.contains("else if (shouldOpen && activeCollapseAnchor && activeCollapseAnchor.springKey === key)"))
        XCTAssertTrue(html.contains(".tl-think-block {\n            display: flex;\n            align-items: flex-start;\n            gap: 7px;\n            padding-left: 10px;\n            margin: 3px 0;\n            max-height: 220px;\n            overflow: auto;"))
        XCTAssertTrue(html.contains(".tl-p-panel.tone-tool[data-panel-activity-id]:not(.open)"))
    }

    @MainActor
    func testStableDeltaItemIDKeepsToolPanelTransitionKeyIdenticalAcrossEngineAndUI() {
        let turnID = UUID()
        var engineTurn = AgentTurnRecord(id: turnID, userMessage: "run tools")
        var uiTurn = AgentTurnRecord(id: turnID, userMessage: "run tools")

        for turnDelta in [
            ProviderStreamDelta.toolCallStarted(id: "call_1", title: "Read File", kind: "read", input: "a.swift", segmentKey: "read"),
            ProviderStreamDelta.toolCallStarted(id: "call_2", title: "Run Tests", kind: "execute", input: "swift test", segmentKey: "execute"),
            ProviderStreamDelta.subagentUpdated(SubagentUpdatePayload(subagentID: "sub_1", title: "Explorer", status: .running))
        ] {
            _ = engineTurn.apply(delta: turnDelta)
            _ = uiTurn.apply(delta: turnDelta)
        }

        XCTAssertEqual(engineTurn.items.map(\.id), uiTurn.items.map(\.id))

        let engineBlocks = AlmaTimelineSegment.coalesceVisibleBlocks(
            from: AlmaTimelineSegment.group(engineTurn.items, isTurnActive: true)
        )
        let uiBlocks = AlmaTimelineSegment.coalesceVisibleBlocks(
            from: AlmaTimelineSegment.group(uiTurn.items, isTurnActive: true)
        )
        XCTAssertEqual(engineBlocks.map(\.stableTransitionID), uiBlocks.map(\.stableTransitionID))
    }

    @MainActor
    func testPreservingExistingItemIDsPreventsMidTurnSubagentSnapshotFromReplacingToolRowKey() {
        let threadID = UUID()
        let turnID = UUID()
        let uiTool1ID = UUID()
        let uiTool2ID = UUID()
        let uiThinkID = UUID()
        let engineTool1ID = UUID()
        let engineTool2ID = UUID()
        let engineThinkID = UUID()
        let engineSubagentID = UUID()

        let existingThread = AgentThreadRecord(
            id: threadID,
            title: "Subagent Turn",
            turns: [
                AgentTurnRecord(
                    id: turnID,
                    userMessage: "check",
                    items: [
                        AgentTurnItem(id: uiThinkID, kind: .thinking(text: "thinking", isStreaming: false, durationSeconds: 1.0)),
                        AgentTurnItem(id: uiTool1ID, kind: .toolCall(id: "call_1", title: "Read", kind: "read", input: "a.swift", output: nil, status: .inputAvailable, segmentKey: "read", durationMs: nil)),
                        AgentTurnItem(id: uiTool2ID, kind: .toolCall(id: "call_2", title: "Grep", kind: "search", input: "foo", output: nil, status: .inputAvailable, segmentKey: "search", durationMs: nil)),
                    ]
                )
            ]
        )

        let incomingThread = AgentThreadRecord(
            id: threadID,
            title: "Subagent Turn",
            turns: [
                AgentTurnRecord(
                    id: turnID,
                    userMessage: "check",
                    items: [
                        AgentTurnItem(id: engineThinkID, kind: .thinking(text: "thinking", isStreaming: false, durationSeconds: 1.0)),
                        AgentTurnItem(id: engineTool1ID, kind: .toolCall(id: "call_1", title: "Read", kind: "read", input: "a.swift", output: "ok", status: .outputAvailable, segmentKey: "read", durationMs: 12)),
                        AgentTurnItem(id: engineTool2ID, kind: .toolCall(id: "call_2", title: "Grep", kind: "search", input: "foo", output: nil, status: .inputAvailable, segmentKey: "search", durationMs: nil)),
                        AgentTurnItem(id: engineSubagentID, kind: .subagent(id: "sub_1", title: "Subagent", role: nil, agentType: nil, modelID: nil, status: .running, prompt: nil, resultText: nil, errorMessage: nil, childThreadID: nil, childSessionID: nil, usage: nil, durationMs: nil)),
                    ]
                )
            ]
        )

        let reconciled = incomingThread.preservingExistingItemIDs(from: existingThread)
        XCTAssertEqual(reconciled.turns[0].items.map(\.id), [uiThinkID, uiTool1ID, uiTool2ID, engineSubagentID])

        let beforeBlocks = AlmaTimelineSegment.coalesceVisibleBlocks(
            from: AlmaTimelineSegment.group(existingThread.turns[0].items, isTurnActive: true)
        )
        let afterBlocks = AlmaTimelineSegment.coalesceVisibleBlocks(
            from: AlmaTimelineSegment.group(reconciled.turns[0].items, isTurnActive: true)
        )
        XCTAssertEqual(beforeBlocks.first?.stableTransitionID, afterBlocks.first?.stableTransitionID)
        XCTAssertEqual(Set(afterBlocks.map(\.stableTransitionID)).count, afterBlocks.count)
    }

    @MainActor
    func testWebTimelineControllerInPlaceUserSendEntryAndSmoothScrollGuards() {
        let controller = AlmaWebTimelineController()
        let turnID = UUID()
        let turn = AgentTurnRecord(id: turnID, userMessage: "首条消息")
        let thread = AgentThreadRecord(id: UUID(), title: "Cold Start Entry", turns: [turn])
        let row = AlmaWebTimelineRow(
            rowKey: "hdr-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: turnID,
            topSpacing: 0,
            contentSignature: 1,
            kind: .turnHeader(turn: turn, turnNumber: 1, handover: nil, isHighlighted: false)
        )
        let geom = AlmaWebTimelineGeometry(
            viewportWidth: 800,
            columnOriginX: 40,
            contentWidth: 720,
            topPadding: 14,
            bottomSpacerHeight: 80,
            scrollerBottomInset: 40
        )

        controller.apply(
            thread: thread,
            rows: [row],
            geometry: geom,
            colorScheme: .dark,
            typography: MarkdownTypographyStyle.current(),
            liquidGlassEnabled: false,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            sendAnimationStyle: .handoffPush,
            initialPlacement: .bottom,
            rowStateStore: AlmaTimelineRowStateStore(),
            selectionPillHost: AlmaSelectionPillHost(),
            snapToBottomToken: 0,
            sendScrollToken: 1,
            recentSentTurnIDs: [turnID],
            clearSelectionToken: 0
        )
        controller.clearForReuseOrDismantle()

        let smoothJS = AlmaWKWebView.smoothScrollScriptSourceForTesting
        XCTAssertTrue(smoothJS.contains("let activeCachedMaxTop = 0;"))
        XCTAssertTrue(smoothJS.contains("options.maxDurationMs"))
        XCTAssertTrue(smoothJS.contains("if (isBottom && e && typeof e.deltaY === 'number' && e.deltaY >= -0.5) return;"))

        let html = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(html.contains("function settleSpacerForSendTarget()"))
        XCTAssertTrue(html.contains("if (window.__difIsScrollingToBottom) {\n                                if (window.__difRefreshSmoothScrollBottom) window.__difRefreshSmoothScrollBottom();\n                            } else if (isGeometryOnlyPatch && spacerAnimState.raf)"))
        XCTAssertTrue(html.contains("function triggerUserBubbleEntry(turnID, entryClass)"))
    }

    @MainActor
    func testViewportSizeUpdateAndContainerWidthCallbackIgnoreZeroReparenting() {
        let valid = CGSize(width: 900, height: 720)
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedViewportSizeUpdate(current: .zero, candidate: valid),
            valid
        )
        XCTAssertNil(
            AgentTimelineScrollView.resolvedViewportSizeUpdate(current: valid, candidate: .zero),
            "Transient zero bounds during host reparenting must never wipe out a valid viewportSize"
        )
        XCTAssertNil(
            AgentTimelineScrollView.resolvedViewportSizeUpdate(current: valid, candidate: CGSize(width: 900, height: 0.5))
        )
        XCTAssertNil(
            AgentTimelineScrollView.resolvedViewportSizeUpdate(current: valid, candidate: CGSize(width: 900.2, height: 720.2))
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedViewportSizeUpdate(current: valid, candidate: CGSize(width: 900, height: 680)),
            CGSize(width: 900, height: 680)
        )

        let container = AlmaWebTimelineController.ContainerView(frame: .zero)
        var widthChangeCount = 0
        container.onWidthChanged = {
            widthChangeCount += 1
        }

        container.setFrameSize(.zero)
        XCTAssertEqual(widthChangeCount, 0, "Zero container frame must not trigger width change")

        container.setFrameSize(valid)
        XCTAssertEqual(widthChangeCount, 1)

        // Height-only change and transient zero reparenting must not trigger spurious width changes.
        container.setFrameSize(CGSize(width: 900, height: 600))
        container.setFrameSize(.zero)
        container.setFrameSize(CGSize(width: 900.2, height: 720))
        XCTAssertEqual(widthChangeCount, 1)

        container.setFrameSize(CGSize(width: 1024, height: 720))
        XCTAssertEqual(widthChangeCount, 2)
    }

    @Observable
    @MainActor
    private final class MinimapDiffSwitchProbeState {
        var showAgent = true
        var thread: AgentThreadRecord?
    }

    @MainActor
    func testMinimapRemainsMountedAfterDiffSwitchForBothPoolMissAndPoolHit() {
        struct Harness: View {
            let viewModel: AgentWorkspaceViewModel
            let pool: AgentTimelineHostPool
            let state: MinimapDiffSwitchProbeState
            var body: some View {
                ZStack {
                    if state.showAgent {
                        AgentTimelineScrollView(
                            viewModel: viewModel,
                            thread: state.thread,
                            containerWidth: 900,
                            bottomOverlayInset: 140,
                            externalHostPool: pool
                        )
                        .frame(width: 900, height: 700)
                    } else {
                        Color.clear.frame(width: 900, height: 700)
                    }
                }
                .frame(width: 900, height: 700)
            }
        }

        func containsMinimapRail(_ view: NSView) -> Bool {
            if String(describing: type(of: view)).contains("TimelineRailWheelMonitorBridge") {
                return true
            }
            return view.subviews.contains { containsMinimapRail($0) }
        }

        _ = NSApplication.shared

        let vm = AgentWorkspaceViewModel()
        let turnsA = (0..<8).map { AgentTurnRecord(userMessage: "A \($0)", assistantMarkdown: "Reply A \($0)", status: .completed) }
        let turnsB = (0..<8).map { AgentTurnRecord(userMessage: "B \($0)", assistantMarkdown: "Reply B \($0)", status: .completed) }
        let threadA = AgentThreadRecord(title: "Session A", turns: turnsA)
        let threadB = AgentThreadRecord(title: "Session B", turns: turnsB)
        vm.threads = [threadA, threadB]
        vm.selectedThreadID = threadA.id

        let pool = AgentTimelineHostPool()
        let state = MinimapDiffSwitchProbeState()
        state.thread = threadA

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let root = NSHostingView(rootView: Harness(viewModel: vm, pool: pool, state: state))
        root.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        window.contentView = root
        window.orderBack(nil)

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        let hvA = pool.entry(for: threadA.id)?.hostingView
        XCTAssertNotNil(hvA)
        XCTAssertTrue(hvA.map(containsMinimapRail) ?? false)

        // Simulate switching to another project's Diff (unmounts AgentWorkspaceView), then to another project's idle session (Pool MISS).
        state.showAgent = false
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        vm.selectedThreadID = threadB.id
        state.thread = threadB
        state.showAgent = true
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        let hvB = pool.entry(for: threadB.id)?.hostingView
        XCTAssertNotNil(hvB)
        XCTAssertTrue(hvB.map(containsMinimapRail) ?? false, "Minimap must remain mounted on Pool MISS after returning from Diff")

        // Switch to Diff again so ContainerView is unmounted, then recreate via makeNSView(frame: .zero) directly hitting pooled Session A (Pool HIT).
        state.showAgent = false
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        vm.selectedThreadID = threadA.id
        state.thread = threadA
        state.showAgent = true
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        XCTAssertTrue(hvA.map(containsMinimapRail) ?? false, "Minimap must remain mounted on Pool HIT after returning from Diff")

        window.contentView = nil
        window.close()
    }

    func testShouldResumeBackgroundAutoExpandRules() {
        XCTAssertTrue(
            AgentTimelineScrollView.shouldResumeBackgroundAutoExpand(
                isFlatAlmaMode: true,
                isSlotVisible: true,
                visibleWindowCount: 36,
                totalTurnCount: 44,
                hasActivePrewarmForThread: false
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldResumeBackgroundAutoExpand(
                isFlatAlmaMode: false,
                isSlotVisible: true,
                visibleWindowCount: 36,
                totalTurnCount: 44,
                hasActivePrewarmForThread: false
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldResumeBackgroundAutoExpand(
                isFlatAlmaMode: true,
                isSlotVisible: false,
                visibleWindowCount: 36,
                totalTurnCount: 44,
                hasActivePrewarmForThread: false
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldResumeBackgroundAutoExpand(
                isFlatAlmaMode: true,
                isSlotVisible: true,
                visibleWindowCount: 44,
                totalTurnCount: 44,
                hasActivePrewarmForThread: false
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldResumeBackgroundAutoExpand(
                isFlatAlmaMode: true,
                isSlotVisible: true,
                visibleWindowCount: 36,
                totalTurnCount: 44,
                hasActivePrewarmForThread: true
            )
        )
        XCTAssertFalse(
            AgentTimelineScrollView.shouldResumeBackgroundAutoExpand(
                isFlatAlmaMode: true,
                isSlotVisible: true,
                visibleWindowCount: 0,
                totalTurnCount: 0,
                hasActivePrewarmForThread: false
            )
        )
    }

    func testExpandedWindowCountAfterLoadEarlier() {
        XCTAssertEqual(
            AgentTimelineScrollView.expandedWindowCountAfterLoadEarlier(
                currentWindowCount: 36,
                totalTurnCount: 44,
                batchCount: 24
            ),
            44
        )
        XCTAssertEqual(
            AgentTimelineScrollView.expandedWindowCountAfterLoadEarlier(
                currentWindowCount: 12,
                totalTurnCount: 50,
                batchCount: 24
            ),
            36
        )
        XCTAssertEqual(
            AgentTimelineScrollView.expandedWindowCountAfterLoadEarlier(
                currentWindowCount: 12,
                totalTurnCount: 50,
                batchCount: 24,
                loadAll: true
            ),
            50
        )
        XCTAssertEqual(
            AgentTimelineScrollView.expandedWindowCountAfterLoadEarlier(
                currentWindowCount: 10,
                totalTurnCount: 0,
                batchCount: 24
            ),
            0
        )
    }

    func testEarlierBannerHTMLIncludesLoadingFeedbackAttributes() {
        let rowSingle = AlmaWebTimelineRow(
            rowKey: "earlier-single",
            turnID: UUID(),
            scrollUUID: nil,
            topSpacing: 0,
            contentSignature: 1,
            kind: .earlierBanner(threadID: UUID(), hiddenOlderCount: 8, totalTurns: 44, batchCount: 24)
        )
        let htmlSingle = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            rowSingle,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: .default,
            rowStateStore: nil,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(htmlSingle.contains("data-tl-action=\"load-earlier\""))
        XCTAssertTrue(htmlSingle.contains("data-label-default="))
        XCTAssertTrue(htmlSingle.contains("data-label-loading="))
        XCTAssertTrue(htmlSingle.contains("tl-btn-label"))
        XCTAssertFalse(htmlSingle.contains("data-tl-action=\"load-all\""))

        let rowBoth = AlmaWebTimelineRow(
            rowKey: "earlier-both",
            turnID: UUID(),
            scrollUUID: nil,
            topSpacing: 0,
            contentSignature: 2,
            kind: .earlierBanner(threadID: UUID(), hiddenOlderCount: 30, totalTurns: 66, batchCount: 24)
        )
        let htmlBoth = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            rowBoth,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: .default,
            rowStateStore: nil,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(htmlBoth.contains("data-tl-action=\"load-earlier\""))
        XCTAssertTrue(htmlBoth.contains("data-tl-action=\"load-all\""))
        XCTAssertTrue(htmlBoth.contains("data-label-loading="))
        let labelOccurrences = htmlBoth.components(separatedBy: "class=\"tl-btn-label\"").count - 1
        XCTAssertEqual(labelOccurrences, 2)
    }

    func testPrewarmRangesCoverUnmountedOlderTurns() {
        let ranges = AgentTimelineScrollView.prewarmRanges(
            totalTurns: 44,
            windowCount: 44,
            mountedWindowCount: 36
        )
        XCTAssertEqual(ranges.nearRange, 34..<44)
        XCTAssertEqual(ranges.mountedOlderRange, 8..<34)
        XCTAssertEqual(ranges.unmountedOlderRange, 0..<8)

        let fullMounted = AgentTimelineScrollView.prewarmRanges(
            totalTurns: 20,
            windowCount: 20,
            mountedWindowCount: 20
        )
        XCTAssertEqual(fullMounted.nearRange, 10..<20)
        XCTAssertEqual(fullMounted.mountedOlderRange, 0..<10)
        XCTAssertTrue(fullMounted.unmountedOlderRange.isEmpty)
    }

    func testShouldTriggerLoadEarlierFallbackResync() {
        // Active thread advancing from 36 -> 44 should let SwiftUI recompute normally
        XCTAssertFalse(
            AgentTimelineScrollView.shouldTriggerLoadEarlierFallbackResync(
                wasActiveWindowThread: true,
                currentWindowCount: 36,
                nextCount: 44
            )
        )
        // Inactive window thread relies on windowSyncNonce bump instead of pushing stale latestRows
        XCTAssertFalse(
            AgentTimelineScrollView.shouldTriggerLoadEarlierFallbackResync(
                wasActiveWindowThread: false,
                currentWindowCount: 44,
                nextCount: 44
            )
        )
        // Active thread already at total turns triggers fallback resync if stale banner remains in DOM
        XCTAssertTrue(
            AgentTimelineScrollView.shouldTriggerLoadEarlierFallbackResync(
                wasActiveWindowThread: true,
                currentWindowCount: 44,
                nextCount: 44
            )
        )
    }

    @MainActor
    func testWebTimelineCommandCollapsePreventsJitterAndRunningBarCrossover() {
        let html = AlmaWebTimelineController.shellHTML(initialTheme: "")
        // Pre-extend integer collapse floor before shrinking DOM box heights so WebKit never clamps scrollY mid-frame
        XCTAssertTrue(html.contains("const clamped = nextH > 0.25 ? Math.ceil(nextH) : 0;"))
        XCTAssertTrue(html.contains("if (activeCollapseAnchor && prevScrollY > 0.5 && plannedShrink > 0.1)"))
        XCTAssertTrue(html.contains("function clearCollapseAnchorForUserScroll()"))
        XCTAssertTrue(html.contains("function detachFromBottomForUser(notifyMetrics)"))
        XCTAssertTrue(html.contains("if (activeCollapseAnchor && (anchorSpringFinished || !activeCollapseSprings.has(activeCollapseAnchor.springKey)))"))
        // Match tool auto-collapse spring speed to grow speed with unified natural-height maxScroll, and preserve continuous opacity/lastAt/isManual across patches
        XCTAssertTrue(html.contains("function remainingActiveGrowExpansion()"))
        XCTAssertTrue(html.contains("const maxScrollForGrow = Math.max(0, prevNatDocH - viewH);"))
        XCTAssertTrue(html.contains("const sameDirExisting = !!(existing && !existing.isGrow && existing.open === shouldOpen);"))
        XCTAssertTrue(html.contains("const effectiveManual = !!(isManual || (sameDirExisting && existing.isManual));"))
        XCTAssertTrue(html.contains("const isToolAuto = (typeof key === 'string') && (key.indexOf('ptool:') === 0 || key.indexOf('tool:') === 0 || key.indexOf('pout:') === 0);"))
        XCTAssertTrue(html.contains("isManual: effectiveManual,"))
        XCTAssertTrue(html.contains("let deferCollapseAnchorApply = false;"))
        XCTAssertTrue(html.contains("deferCollapseAnchorApply = true;"))
        XCTAssertFalse(html.contains("deferAnchorApply:"))
        XCTAssertFalse(html.contains("ex.omega > 12"))
        // preserveExistingAnchor must never resurrect a released anchor or interrupt active bottom chase
        XCTAssertTrue(html.contains("if (preserveExistingAnchor) {\n            if (activeCollapseAnchor"))
        // Release non-manual collapse anchor cleanly via unified helper without upward scrollY truncation
        XCTAssertTrue(html.contains("function releaseCollapseAnchorIfLiveGrowth(viewH)"))
        XCTAssertTrue(html.contains("curOverflowNow >= -0.5 || (remGrowNow > 0.5 && curScrollNow <= 0.5)"))
        // Unified effective chase target and running bar pin condition (accounting for remaining collapse shrink)
        XCTAssertTrue(html.contains("function effectiveBottomChaseTarget(viewH, minY)"))
        XCTAssertTrue(html.contains("function shouldPinRunningBar(rowRect, effectiveBottomY, maxScroll)"))
        XCTAssertTrue(html.contains("const nearBottomAfterCollapse = ((docH - remainingActiveCollapseShrink()) - (curScrollY + viewH)) <= 48;"))
        XCTAssertTrue(html.contains("syncRunningBarLayout(prevBarInfo, wasNearBottom,"))
        // Off-screen auto-collapse anchors bottom edge using activeCollapseAnchor.fromH/targetH consistently across handoffs; multi-tool sync & true content height measurement
        XCTAssertTrue(html.contains("const anchorBottomEdge = !isManual && headerAboveViewport && !viewportWouldBeBlank;"))
        XCTAssertTrue(html.contains("function syncActiveCollapseAnchor(anchorSt, isFinished)"))
        XCTAssertTrue(html.contains("const baseFrom = activeCollapseAnchor.fromH;"))
        XCTAssertTrue(html.contains("const startVel = sameDirExisting ? existing.vel : 0;"))
        XCTAssertFalse(html.contains("wasNearBottomBeforeSnap"))
        XCTAssertTrue(html.contains("if (st.box.scrollHeight <= st.box.clientHeight + 1 && st.box.firstElementChild)"))
        XCTAssertTrue(html.contains("(st.isGrow && st.curH > st.targetH)"))
        XCTAssertTrue(html.contains("const consumedFloorToZero = wasAtDocBottom && prevFloorAtStart > 0.25 && collapseFloorH <= 0.25;"))
        XCTAssertTrue(html.contains("const syncMaxStep = Math.max(40, Math.max(0, natDelta) + 4);"))
        XCTAssertTrue(html.contains("function handoffGrowToCollapse("))
        XCTAssertTrue(html.contains("if (box.classList && box.classList.contains('tl-p-tool-collapse'))"))
        // Detached user reading earlier turns must never be hijacked or blocked from scrolling by off-screen tool collapses
        XCTAssertTrue(html.contains("if (!isManual && (userDetached || (viewH > 0 && startTop >= viewH - 0.5)))"))
        XCTAssertTrue(html.contains("if (window.__difIsProgrammaticScrolling || (!activeCollapseAnchor.isManual && userDetached))"))
        XCTAssertTrue(html.contains("|| (patch.removals && patch.removals.length > 0)"))
    }

    @MainActor
    func testPanelSingleCompletedCommandCollapsesImmediatelyInCollapsedMode() {
        let turnID = UUID()
        let itemID = UUID()
        let panelID = "active-tool-panel-\(itemID.uuidString)"
        let runningEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: itemID,
            callID: "cmd-single-1",
            title: "核对道具变更通知协议号与记录上限常量",
            kind: "execute",
            input: "rg -n \"MSG_GS_C_NOTIFY_ITEMS_CHANGE\" message/MsgType.lua || true",
            output: nil,
            status: .inputAvailable,
            segmentKey: nil,
            durationMs: nil,
            createdAt: Date()
        )
        let doneEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: itemID,
            callID: "cmd-single-1",
            title: "核对道具变更通知协议号与记录上限常量",
            kind: "execute",
            input: "rg -n \"MSG_GS_C_NOTIFY_ITEMS_CHANGE\" message/MsgType.lua || true",
            output: "line 1\nline 2",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 120,
            createdAt: Date()
        )
        let runningRow = AlmaWebTimelineRow(
            rowKey: "pb-\(panelID)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 1,
            kind: .panelBlock(
                turnID: turnID,
                block: .activeToolPanel(id: panelID, entries: [runningEntry]),
                isTurnActive: true,
                thinkingDurationSeconds: nil,
                keepExpandedIDs: [itemID],
                followedItemIDs: [],
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let doneRow = AlmaWebTimelineRow(
            rowKey: "pb-\(panelID)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 2,
            kind: .panelBlock(
                turnID: turnID,
                block: .activeToolPanel(id: panelID, entries: [doneEntry]),
                isTurnActive: true,
                thinkingDurationSeconds: nil,
                keepExpandedIDs: [itemID],
                followedItemIDs: [itemID],
                subagentActivities: [:],
                isHighlighted: false
            )
        )

        let runningHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            runningRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: .default,
            rowStateStore: nil,
            expandedChangedFilesAll: false
        )
        let doneHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            doneRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: .default,
            rowStateStore: nil,
            expandedChangedFilesAll: false
        )
        let toolDOMID = "ptool-\(panelID)-\(doneEntry.id)"
        XCTAssertTrue(runningHTML.contains("<div class=\"tl-p-tool-item running open\" data-panel-tool-id=\"\(toolDOMID)\">"))
        XCTAssertTrue(doneHTML.contains("<div class=\"tl-p-tool-item\" data-panel-tool-id=\"\(toolDOMID)\">"))
        XCTAssertFalse(doneHTML.contains("<div class=\"tl-p-tool-item open\" data-panel-tool-id=\"\(toolDOMID)\">"))

        // Manual user expansion must still override default collapsed state.
        let store = AlmaTimelineRowStateStore()
        store.panelToolExpandedByID[toolDOMID] = true
        let manuallyOpenedHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            doneRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: .default,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(manuallyOpenedHTML.contains("<div class=\"tl-p-tool-item open\" data-panel-tool-id=\"\(toolDOMID)\">"))
    }

    @MainActor
    func testCollapsedModeKeepsFileReadWriteCollapsedWhileRunningAndExpandsOtherTools() {
        let turnID = UUID()
        let readItemID = UUID()
        let writeItemID = UUID()
        let editItemID = UUID()
        let searchItemID = UUID()
        let panelID = "active-tool-panel-mix"

        let runningRead = AlmaTimelineSegment.ToolCallEntry(
            itemID: readItemID,
            callID: "read-1",
            title: "read_file",
            kind: "read",
            input: #"{"Path":"Sources/App.swift"}"#,
            output: nil,
            status: .inputAvailable
        )
        let runningWrite = AlmaTimelineSegment.ToolCallEntry(
            itemID: writeItemID,
            callID: "write-1",
            title: "write_file",
            kind: "write",
            input: #"{"Path":"Sources/New.swift","Content":"let a = 1"}"#,
            output: nil,
            status: .inputAvailable
        )
        let runningEdit = AlmaTimelineSegment.ToolCallEntry(
            itemID: editItemID,
            callID: "edit-1",
            title: "edit_file",
            kind: "edit",
            input: #"{"Path":"Sources/App.swift","Target":"old","Replacement":"new"}"#,
            output: nil,
            status: .inputAvailable
        )
        let runningSearch = AlmaTimelineSegment.ToolCallEntry(
            itemID: searchItemID,
            callID: "search-1",
            title: "grep_search",
            kind: "search",
            input: #"{"query":"AgentToolDisclosureMode"}"#,
            output: nil,
            status: .inputAvailable
        )
        let doneSearch = AlmaTimelineSegment.ToolCallEntry(
            itemID: searchItemID,
            callID: "search-1",
            title: "grep_search",
            kind: "search",
            input: #"{"query":"AgentToolDisclosureMode"}"#,
            output: "Settings.swift:477",
            status: .outputAvailable
        )

        let runningRow = AlmaWebTimelineRow(
            rowKey: "pb-\(panelID)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 1,
            kind: .panelBlock(
                turnID: turnID,
                block: .activeToolPanel(id: panelID, entries: [runningRead, runningWrite, runningEdit, runningSearch]),
                isTurnActive: true,
                thinkingDurationSeconds: nil,
                keepExpandedIDs: [readItemID, writeItemID, editItemID, searchItemID],
                followedItemIDs: [],
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let doneSearchRow = AlmaWebTimelineRow(
            rowKey: "pb-\(panelID)-done",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 2,
            kind: .panelBlock(
                turnID: turnID,
                block: .activeToolPanel(id: panelID, entries: [doneSearch]),
                isTurnActive: true,
                thinkingDurationSeconds: nil,
                keepExpandedIDs: [searchItemID],
                followedItemIDs: [],
                subagentActivities: [:],
                isHighlighted: false
            )
        )

        let runningHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            runningRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: .default,
            rowStateStore: nil,
            expandedChangedFilesAll: false
        )
        let doneSearchHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            doneSearchRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: .default,
            rowStateStore: nil,
            expandedChangedFilesAll: false
        )

        XCTAssertTrue(runningHTML.contains("<div class=\"tl-p-tool-item running\" data-panel-tool-id=\"ptool-\(panelID)-\(runningRead.id)\">"))
        XCTAssertTrue(runningHTML.contains("<div class=\"tl-p-tool-item running\" data-panel-tool-id=\"ptool-\(panelID)-\(runningWrite.id)\">"))
        XCTAssertTrue(runningHTML.contains("<div class=\"tl-p-tool-item running\" data-panel-tool-id=\"ptool-\(panelID)-\(runningEdit.id)\">"))
        XCTAssertTrue(runningHTML.contains("<div class=\"tl-p-tool-item running open\" data-panel-tool-id=\"ptool-\(panelID)-\(runningSearch.id)\">"))
        XCTAssertTrue(doneSearchHTML.contains("<div class=\"tl-p-tool-item\" data-panel-tool-id=\"ptool-\(panelID)-\(doneSearch.id)\">"))

        // Manual expansion of a running write tool must still work.
        let store = AlmaTimelineRowStateStore()
        let writeDOMID = "ptool-\(panelID)-\(runningWrite.id)"
        store.panelToolExpandedByID[writeDOMID] = true
        let manuallyOpenedWriteHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            runningRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: .default,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(manuallyOpenedWriteHTML.contains("<div class=\"tl-p-tool-item running open\" data-panel-tool-id=\"\(writeDOMID)\">"))
    }
}
