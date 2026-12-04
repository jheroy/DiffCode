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
    func testMessageFlightGlobalCoordinateAndLongScrollParallelSync() throws {
        let coordinator = AgentMessageFlightCoordinator()
        coordinator.updateOverlayGlobalOrigin(CGPoint(x: 100, y: 200))
        coordinator.updateComposerEditorGlobalRect(CGRect(x: 124, y: 820, width: 520, height: 42))

        coordinator.beginOutgoingFlight(text: "测试精准坐标", attachments: [], maxBubbleWidth: 480)
        let flight = try XCTUnwrap(coordinator.activeFlight)
        XCTAssertEqual(flight.sourceRect, CGRect(x: 24, y: 620, width: 520, height: 42))

        let turnID = UUID()
        coordinator.bindOptimisticTurnID(turnID)

        // Offscreen target below composer must NOT set a fake bottom-right targetRect or launch prematurely.
        coordinator.reportTargetGlobalRect(CGRect(x: 500, y: 950, width: 120, height: 34), for: turnID)
        XCTAssertNil(coordinator.activeFlight?.targetRect)
        XCTAssertFalse(coordinator.activeFlight?.isLaunched ?? true)

        // Top-right target (e.g. first message of a new thread) converts cleanly from global to overlay space.
        coordinator.reportTargetGlobalRect(CGRect(x: 500, y: 240, width: 120, height: 34), for: turnID)
        XCTAssertEqual(coordinator.activeFlight?.targetRect, CGRect(x: 400, y: 40, width: 120, height: 34))
        coordinator.finishFlight(id: flight.id, turnID: turnID)

        // Two-stage space-clearance flow: holds flight while scrolling up, records settled target, then releases.
        coordinator.beginOutgoingFlight(text: "顶部发消息", attachments: [], maxBubbleWidth: 480)
        let longFlight = try XCTUnwrap(coordinator.activeFlight)
        let longTurnID = UUID()
        coordinator.bindOptimisticTurnID(longTurnID)
        coordinator.beginWaitingForSpaceClearance(for: longTurnID)
        XCTAssertTrue(coordinator.activeFlight?.isWaitingForSpaceClearance ?? false)
        coordinator.reportTargetGlobalRect(CGRect(x: 500, y: 740, width: 120, height: 34), for: longTurnID)
        XCTAssertEqual(coordinator.activeFlight?.targetRect, CGRect(x: 400, y: 540, width: 120, height: 34))
        XCTAssertFalse(coordinator.activeFlight?.isLaunched ?? true)
        coordinator.notifySpaceReadyAndLaunch(for: longTurnID)
        XCTAssertFalse(coordinator.activeFlight?.isWaitingForSpaceClearance ?? true)
        coordinator.finishFlight(id: longFlight.id, turnID: longTurnID)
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

        // Far jump upward pre-positions one lead runway below the target so glide still moves upward.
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

        // Far jump downward pre-positions one lead runway above the target so glide moves downward.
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
        let preposition = plan.prepositionOffsetY ?? 1_200

        let jumpGen = scroller.beginProgrammaticTimelineJump()
        XCTAssertTrue(scroller.teleportTopOffsetForTimelineJump(preposition, generation: jumpGen))
        XCTAssertEqual(scroller.currentTopOffsetY() ?? -1, preposition, accuracy: 0.5)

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
}
