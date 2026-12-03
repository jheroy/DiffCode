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

        // Crossing full-screen boundary pins synchronously on frame 0 so inline->overlay swap has zero offset jump.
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
                hasPinnedOverlayActive: true,
                isChaseTimerActive: false
            ),
            .pinToBottomImmediately
        )

        // Full-screen with pinned overlay and large burst glides upward with critically damped spring.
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

        // Full-screen without pinned overlay (e.g. trace == nil) pins synchronously so inline bottom never lags.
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
            .pinToBottomImmediately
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

    func testSmallStreamingDeltaDoesNotStayLockedInChaseSpring() {
        // After a large burst activates the chase timer, regular small streaming line increments
        // must pin immediately to the pinned status bar instead of accumulating multi-frame lag.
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
                isChaseTimerActive: true
            ),
            .pinToBottomImmediately
        )
        // A genuine large jump (> 24pt) still glides smoothly with the critically damped spring.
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
                isChaseTimerActive: false
            ),
            .chaseBottomCriticallyDamped
        )
    }
}
