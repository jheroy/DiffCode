import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import DifKit

final class AgentTimelineGroupingTests: XCTestCase {
    func testResolvedRuntimeRequestsMergeWithThinkingAndToolsIntoSingleActivityGroup() {
        let thinkingItem = AgentTurnItem(
            kind: .thinking(text: "Checking repository files", isStreaming: false, durationSeconds: 1.2)
        )
        let firstToolItem = AgentTurnItem(
            kind: .toolCall(
                id: "call-read",
                title: "Read Sources/Dif/App.swift",
                kind: "read",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 35
            )
        )
        let firstResolution = RuntimeRequestResolution(
            decision: .allowOnce,
            resolvedAt: Date(timeIntervalSince1970: 1_700_000_001)
        )
        let firstPermissionItem = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-1",
                title: "File write permission",
                detail: "Sources/Dif/Foo.swift",
                questions: [],
                resolution: firstResolution
            )
        )
        let secondToolItem = AgentTurnItem(
            kind: .toolCall(
                id: "call-edit",
                title: "Edit Sources/Dif/Foo.swift",
                kind: "edit",
                input: "patch",
                output: "applied",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 70
            )
        )
        let secondResolution = RuntimeRequestResolution(
            decision: .allowAlways,
            resolvedAt: Date(timeIntervalSince1970: 1_700_000_002)
        )
        let secondPermissionItem = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-2",
                title: "Run swift build",
                detail: "swift build",
                questions: [],
                resolution: secondResolution
            )
        )

        let segments = AlmaTimelineSegment.group([
            thinkingItem,
            firstToolItem,
            firstPermissionItem,
            secondToolItem,
            secondPermissionItem,
        ])

        XCTAssertEqual(segments.count, 1)
        guard case let .activityGroup(groupID, steps) = segments[0] else {
            return XCTFail("Expected single .activityGroup segment, got \(segments)")
        }
        XCTAssertEqual(groupID, "activity-group-\(thinkingItem.id.uuidString)")
        XCTAssertEqual(steps.count, 5)

        guard case let .thinking(step0ItemID, step0Text, step0Duration) = steps[0] else {
            return XCTFail("Expected step 0 to be .thinking, got \(steps[0])")
        }
        XCTAssertEqual(step0ItemID, thinkingItem.id)
        XCTAssertEqual(step0Text, "Checking repository files")
        XCTAssertEqual(step0Duration, 1.2)

        guard case let .toolCall(step1Entry) = steps[1] else {
            return XCTFail("Expected step 1 to be .toolCall, got \(steps[1])")
        }
        XCTAssertEqual(step1Entry.itemID, firstToolItem.id)
        XCTAssertEqual(step1Entry.callID, "call-read")

        guard case let .permissionDecision(
            step2ItemID,
            step2RequestID,
            step2Title,
            step2Detail,
            step2Questions,
            step2Resolution
        ) = steps[2] else {
            return XCTFail("Expected step 2 to be .permissionDecision, got \(steps[2])")
        }
        XCTAssertEqual(step2ItemID, firstPermissionItem.id)
        XCTAssertEqual(step2RequestID, "req-1")
        XCTAssertEqual(step2Title, "File write permission")
        XCTAssertEqual(step2Detail, "Sources/Dif/Foo.swift")
        XCTAssertTrue(step2Questions.isEmpty)
        XCTAssertEqual(step2Resolution, firstResolution)

        guard case let .toolCall(step3Entry) = steps[3] else {
            return XCTFail("Expected step 3 to be .toolCall, got \(steps[3])")
        }
        XCTAssertEqual(step3Entry.itemID, secondToolItem.id)
        XCTAssertEqual(step3Entry.callID, "call-edit")

        guard case let .permissionDecision(
            step4ItemID,
            step4RequestID,
            step4Title,
            step4Detail,
            step4Questions,
            step4Resolution
        ) = steps[4] else {
            return XCTFail("Expected step 4 to be .permissionDecision, got \(steps[4])")
        }
        XCTAssertEqual(step4ItemID, secondPermissionItem.id)
        XCTAssertEqual(step4RequestID, "req-2")
        XCTAssertEqual(step4Title, "Run swift build")
        XCTAssertEqual(step4Detail, "swift build")
        XCTAssertTrue(step4Questions.isEmpty)
        XCTAssertEqual(step4Resolution, secondResolution)
    }

    func testUnresolvedRuntimeRequestBreaksOutAsStandaloneItemOutsideActivityGroup() {
        let thinkingItem = AgentTurnItem(
            kind: .thinking(text: "Inspecting workspace", isStreaming: false, durationSeconds: 1.0)
        )
        let readToolItem = AgentTurnItem(
            kind: .toolCall(
                id: "call-1",
                title: "Read Package.swift",
                kind: "read",
                input: nil,
                output: "contents",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 18
            )
        )
        let waitingToolItem = AgentTurnItem(
            kind: .toolCall(
                id: "req-open",
                title: "Run tests",
                kind: "execute",
                input: "swift test",
                output: nil,
                status: .permissionRequested,
                segmentKey: nil,
                durationMs: nil
            )
        )
        let pendingRequestItem = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-open",
                title: "Run tests",
                detail: "swift test",
                questions: [],
                resolution: nil
            )
        )
        let trailingResolvedItem = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-later",
                title: "Write report",
                detail: nil,
                questions: [],
                resolution: RuntimeRequestResolution(decision: .denyOnce)
            )
        )

        let segments = AlmaTimelineSegment.group([
            thinkingItem,
            readToolItem,
            waitingToolItem,
            pendingRequestItem,
            trailingResolvedItem,
        ])

        XCTAssertEqual(segments.count, 3)

        guard case let .activityGroup(_, groupedSteps) = segments[0] else {
            return XCTFail("Expected leading steps to fold into .activityGroup, got \(segments[0])")
        }
        XCTAssertEqual(groupedSteps.count, 2)

        guard case let .item(standalonePending) = segments[1] else {
            return XCTFail("Expected unresolved .runtimeRequest to be standalone .item, got \(segments[1])")
        }
        XCTAssertEqual(standalonePending.id, pendingRequestItem.id)

        guard case let .item(loneTrailingResolved) = segments[2] else {
            return XCTFail("Expected lone trailing resolved .runtimeRequest to stay standalone .item, got \(segments[2])")
        }
        XCTAssertEqual(loneTrailingResolved.id, trailingResolvedItem.id)
    }

    func testLoneResolvedPermissionStaysStandaloneAndMultipleDecisionsGroup() {
        let question = UserInputQuestion(
            id: "q1",
            header: "Target",
            question: "Which target should run?",
            options: [.init(label: "Dif")]
        )
        let loneResolved = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-question",
                title: "Target selection",
                detail: nil,
                questions: [question],
                resolution: RuntimeRequestResolution(
                    decision: .submitAnswers,
                    answers: ["q1": ["Dif"]],
                    resolvedAt: Date(timeIntervalSince1970: 1_700_000_010)
                )
            )
        )

        let singleSegments = AlmaTimelineSegment.group([loneResolved])
        XCTAssertEqual(singleSegments.count, 1)
        guard case let .item(item) = singleSegments[0] else {
            return XCTFail("Expected lone resolved permission decision to stay .item, got \(singleSegments[0])")
        }
        XCTAssertEqual(item.id, loneResolved.id)

        let denied = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-deny",
                title: "Delete file",
                detail: "Sources/Dif/Old.swift",
                questions: [],
                resolution: RuntimeRequestResolution(decision: .denyAlways)
            )
        )
        let cancelled = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-cancel",
                title: "Cancel prompt",
                detail: nil,
                questions: [],
                resolution: RuntimeRequestResolution(decision: .cancel)
            )
        )

        let multiSegments = AlmaTimelineSegment.group([denied, cancelled])
        XCTAssertEqual(multiSegments.count, 1)
        guard case let .activityGroup(groupID, steps) = multiSegments[0] else {
            return XCTFail("Expected multiple resolved decisions to fold into .activityGroup, got \(multiSegments)")
        }
        XCTAssertEqual(groupID, "activity-group-\(denied.id.uuidString)")
        XCTAssertEqual(steps.count, 2)
    }

    func testActiveStreamingAndRunningItemsRemainOutsideResolvedGroup() {
        let completedThinking = AgentTurnItem(
            kind: .thinking(text: "Done thinking", isStreaming: false, durationSeconds: 0.8)
        )
        let resolvedPermission = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-ok",
                title: "Allow read",
                detail: nil,
                questions: [],
                resolution: RuntimeRequestResolution(decision: .allowOnce)
            )
        )
        let streamingThinking = AgentTurnItem(
            kind: .thinking(text: "Still thinking...", isStreaming: true, durationSeconds: nil)
        )
        let runningTool = AgentTurnItem(
            kind: .toolCall(
                id: "call-running",
                title: "swift build",
                kind: "execute",
                input: "swift build",
                output: nil,
                status: .inputAvailable,
                segmentKey: nil,
                durationMs: nil
            )
        )

        let segments = AlmaTimelineSegment.group([
            completedThinking,
            resolvedPermission,
            streamingThinking,
            runningTool,
        ])

        XCTAssertEqual(segments.count, 3)
        guard case let .activityGroup(_, steps) = segments[0] else {
            return XCTFail("Expected completed thinking + resolved permission to group, got \(segments[0])")
        }
        XCTAssertEqual(steps.count, 2)

        guard case let .item(streamItem) = segments[1],
              case let .item(runItem) = segments[2] else {
            return XCTFail("Expected active streaming/running items to remain standalone .item segments")
        }
        XCTAssertEqual(streamItem.id, streamingThinking.id)
        XCTAssertEqual(runItem.id, runningTool.id)
    }

    func testActiveTurnBeforeReplyKeepsAllThinkingToolsAndDecisionsUnfolded() {
        let thinking1 = AgentTurnItem(kind: .thinking(text: "Checking repo structure", isStreaming: false, durationSeconds: 0.9))
        let tool1 = AgentTurnItem(
            kind: .toolCall(
                id: "call-1",
                title: "Read Package.swift",
                kind: "read",
                input: "Package.swift",
                output: "targets",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 22
            )
        )
        let permission1 = AgentTurnItem(
            kind: .runtimeRequest(
                requestID: "req-1",
                title: "Allow file read",
                detail: "Package.swift",
                questions: [],
                resolution: RuntimeRequestResolution(decision: .allowOnce)
            )
        )
        let thinking2 = AgentTurnItem(kind: .thinking(text: "Analyzing dependencies", isStreaming: false, durationSeconds: 1.1))
        let tool2 = AgentTurnItem(
            kind: .toolCall(
                id: "call-2",
                title: "Search symbols",
                kind: "search",
                input: "rg foo",
                output: nil,
                status: .inputAvailable,
                segmentKey: nil,
                durationMs: nil
            )
        )

        let items = [thinking1, tool1, permission1, thinking2, tool2]
        let segments = AlmaTimelineSegment.group(items, isTurnActive: true)

        XCTAssertEqual(segments.count, 5)
        for (idx, segment) in segments.enumerated() {
            guard case let .item(item) = segment else {
                return XCTFail("Pre-reply active step \(idx) should stay unfolded .item, got \(segment)")
            }
            XCTAssertEqual(item.id, items[idx].id)
        }

        let preReplyIDs = AlmaTimelineSegment.trailingPreReplyItemIDs(
            in: items,
            isTurnActive: true,
            hasAssistantMarkdownFallback: false
        )
        XCTAssertEqual(preReplyIDs, Set(items.map(\.id)))
    }

    func testActiveTurnFoldsPreviousStepsOnceReplyMarkdownBegins() {
        let thinking1 = AgentTurnItem(kind: .thinking(text: "Phase 1 thought", isStreaming: false, durationSeconds: 1.0))
        let tool1 = AgentTurnItem(
            kind: .toolCall(
                id: "call-1",
                title: "Read File A",
                kind: "read",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 15
            )
        )
        let reply1 = AgentTurnItem(kind: .markdown(text: "Let me inspect one more file."))
        let thinking2 = AgentTurnItem(kind: .thinking(text: "Phase 2 thought", isStreaming: false, durationSeconds: 0.7))
        let tool2 = AgentTurnItem(
            kind: .toolCall(
                id: "call-2",
                title: "Read File B",
                kind: "read",
                input: nil,
                output: "done",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 25
            )
        )

        let items = [thinking1, tool1, reply1, thinking2, tool2]
        let segments = AlmaTimelineSegment.group(items, isTurnActive: true)

        XCTAssertEqual(segments.count, 4)
        guard case let .activityGroup(_, beforeReplySteps) = segments[0] else {
            return XCTFail("Expected steps before markdown reply to fold into .activityGroup, got \(segments[0])")
        }
        XCTAssertEqual(beforeReplySteps.count, 2)

        guard case let .item(mdItem) = segments[1], mdItem.id == reply1.id else {
            return XCTFail("Expected reply markdown segment at index 1")
        }
        guard case let .item(postThink) = segments[2], postThink.id == thinking2.id,
              case let .item(postTool) = segments[3], postTool.id == tool2.id else {
            return XCTFail("Expected trailing post-markdown active steps before next reply to stay unfolded")
        }

        let preReplyIDs = AlmaTimelineSegment.trailingPreReplyItemIDs(
            in: items,
            isTurnActive: true,
            hasAssistantMarkdownFallback: false
        )
        XCTAssertEqual(preReplyIDs, [thinking2.id, tool2.id])

        // Once the turn finishes, all completed blocks fold cleanly.
        let finishedSegments = AlmaTimelineSegment.group(items, isTurnActive: false)
        XCTAssertEqual(finishedSegments.count, 3)
        guard case .activityGroup = finishedSegments[0],
              case .item = finishedSegments[1],
              case .activityGroup = finishedSegments[2] else {
            return XCTFail("Expected both pre- and post-reply activity spans to fold when turn finishes")
        }
    }

    func testUnstructuredMarkdownFallbackAllowsActivePreReplyFolding() {
        let thinking1 = AgentTurnItem(kind: .thinking(text: "Thought", isStreaming: false, durationSeconds: 0.5))
        let tool1 = AgentTurnItem(
            kind: .toolCall(
                id: "call-1",
                title: "Run check",
                kind: "execute",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 10
            )
        )

        let segments = AlmaTimelineSegment.group(
            [thinking1, tool1],
            isTurnActive: true,
            hasAssistantMarkdownFallback: true
        )
        XCTAssertEqual(segments.count, 1)
        guard case .activityGroup = segments[0] else {
            return XCTFail("Expected fallback assistant markdown to fold preceding steps")
        }
    }

    func testSubagentItemsGroupOutsideToolActivityAndPreserveOrder() {
        let thinking = AgentTurnItem(kind: .thinking(text: "Planning delegation", isStreaming: false, durationSeconds: 0.4))
        let readTool = AgentTurnItem(
            kind: .toolCall(
                id: "read-1",
                title: "Read AGENTS.md",
                kind: "read",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 8
            )
        )
        let sub1 = AgentTurnItem(kind: .subagent(
            id: "sub-1",
            title: "HelloWorld Tester",
            role: "HelloWorld 测试助手",
            agentType: "self",
            modelID: "gemini-4-hydrogen-high",
            status: .completed,
            prompt: "Reply helloworld",
            resultText: "helloworld",
            errorMessage: nil,
            childThreadID: UUID(),
            childSessionID: "b0e5d3d9-9137-4f86-ab6d-3b058b051812",
            usage: MessageTraceUsage(totalTokens: 1500),
            durationMs: 1200
        ))
        let sub2 = AgentTurnItem(kind: .subagent(
            id: "sub-2",
            title: "Codebase Scanner",
            role: "research",
            agentType: "research",
            modelID: nil,
            status: .running,
            prompt: "Scan files",
            resultText: nil,
            errorMessage: nil,
            childThreadID: UUID(),
            childSessionID: nil,
            usage: nil,
            durationMs: nil
        ))
        let reply = AgentTurnItem(kind: .markdown(text: "Both subagents reported back."))

        let segments = AlmaTimelineSegment.group([thinking, readTool, sub1, sub2, reply], isTurnActive: false)
        XCTAssertEqual(segments.count, 3)

        guard case .activityGroup(_, let steps) = segments[0] else {
            return XCTFail("Expected leading thinking+tool group before subagents")
        }
        XCTAssertEqual(steps.count, 2)

        guard case .subagentGroup(_, let entries) = segments[1] else {
            return XCTFail("Expected dedicated .subagentGroup instead of generic tool group")
        }
        XCTAssertEqual(entries.map(\.subagentID), ["sub-1", "sub-2"])
        XCTAssertEqual(entries[0].title, "HelloWorld Tester")
        XCTAssertEqual(entries[1].status, .running)

        guard case .item(let md) = segments[2], case .markdown = md.kind else {
            return XCTFail("Expected final markdown reply segment")
        }
    }

    func testUserSteerMessageActsAsPhaseBoundaryAndStaysStandaloneBetweenGroups() {
        let thinking1 = AgentTurnItem(kind: .thinking(text: "Initial scan", isStreaming: false, durationSeconds: 0.8))
        let readTool = AgentTurnItem(kind: .toolCall(
            id: "tool-pre",
            title: "Read a.swift",
            kind: "read",
            input: nil,
            output: "ok",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 120
        ))
        let steer = AgentTurnItem(kind: .userSteerMessage(
            text: "Keep it brief",
            fullPrompt: nil,
            attachments: [],
            timestamp: Date()
        ))
        let thinking2 = AgentTurnItem(kind: .thinking(text: "Adjusting plan", isStreaming: false, durationSeconds: 0.5))
        let editTool = AgentTurnItem(kind: .toolCall(
            id: "tool-post",
            title: "Edit b.swift",
            kind: "edit",
            input: nil,
            output: "ok",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 90
        ))

        let items = [thinking1, readTool, steer, thinking2, editTool]
        let activeSegments = AlmaTimelineSegment.group(items, isTurnActive: true)
        XCTAssertEqual(activeSegments.count, 4)
        guard case .activityGroup(_, let preSteps) = activeSegments[0] else {
            return XCTFail("Expected pre-steer steps to fold once steer arrives")
        }
        XCTAssertEqual(preSteps.count, 2)
        guard case .item(let steerSeg) = activeSegments[1], steerSeg.id == steer.id else {
            return XCTFail("Expected standalone userSteerMessage segment")
        }
        guard case .item(let postThinkSeg) = activeSegments[2], postThinkSeg.id == thinking2.id,
              case .item(let postEditSeg) = activeSegments[3], postEditSeg.id == editTool.id else {
            return XCTFail("Expected post-steer steps to stay expanded while active")
        }

        let trailingIDs = AlmaTimelineSegment.trailingPreReplyItemIDs(
            in: items,
            isTurnActive: true,
            hasAssistantMarkdownFallback: false
        )
        XCTAssertEqual(trailingIDs, Set([thinking2.id, editTool.id]))

        let completedSegments = AlmaTimelineSegment.group(items, isTurnActive: false)
        XCTAssertEqual(completedSegments.count, 3)
        guard case .activityGroup = completedSegments[0],
              case .item(let doneSteer) = completedSegments[1], doneSteer.id == steer.id,
              case .activityGroup(_, let postSteps) = completedSegments[2] else {
            return XCTFail("Expected pre-group, standalone steer bubble, and post-group on completion")
        }
        XCTAssertEqual(postSteps.count, 2)
    }

    func testAlmaDotIndicatorPhaseResolvesByTurnAndThreadState() {
        let waitingTurn = AgentTurnRecord(userMessage: "hi", status: .running)
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: waitingTurn), .analyzingMorph)
        XCTAssertEqual(AlmaDotIndicatorPhase.analyzingMorph.orbState, .shaping)

        let thinkingTurn = AgentTurnRecord(
            userMessage: "hi",
            items: [AgentTurnItem(kind: .thinking(text: "analyzing", isStreaming: true, durationSeconds: nil))],
            status: .running
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: thinkingTurn), .particleSphere)
        XCTAssertEqual(AlmaDotIndicatorPhase.particleSphere.orbState, .solving)

        let toolTurn = AgentTurnRecord(
            userMessage: "hi",
            items: [
                AgentTurnItem(kind: .thinking(text: "analyzing", isStreaming: false, durationSeconds: 0.9)),
                AgentTurnItem(kind: .toolCall(
                    id: "tc-1",
                    title: "Read file",
                    kind: "read",
                    input: nil,
                    output: nil,
                    status: .inputAvailable,
                    segmentKey: nil,
                    durationMs: nil
                ))
            ],
            status: .running
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: toolTurn), .triangleMorph)
        XCTAssertEqual(AlmaDotIndicatorPhase.triangleMorph.orbState, .working)

        let followingAfterToolTurn = AgentTurnRecord(
            userMessage: "hi",
            items: [
                AgentTurnItem(kind: .toolCall(
                    id: "tc-2",
                    title: "Read file",
                    kind: "read",
                    input: nil,
                    output: "ok",
                    status: .outputAvailable,
                    segmentKey: nil,
                    durationMs: 120
                ))
            ],
            status: .running
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: followingAfterToolTurn), .circleOrbit)
        XCTAssertEqual(AlmaDotIndicatorPhase.circleOrbit.orbState, .working)

        let followingAfterStructuredThinkingTurn = AgentTurnRecord(
            userMessage: "hi",
            items: [AgentTurnItem(kind: .thinking(text: "done", isStreaming: false, durationSeconds: 1.0))],
            thinkingText: "done",
            status: .running
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: followingAfterStructuredThinkingTurn), .circleOrbit)

        let subagentTurn = AgentTurnRecord(
            userMessage: "hi",
            items: [
                AgentTurnItem(kind: .subagent(
                    id: "sub-1",
                    title: "Worker",
                    role: nil,
                    agentType: nil,
                    modelID: nil,
                    status: .running,
                    prompt: nil,
                    resultText: nil,
                    errorMessage: nil,
                    childThreadID: nil,
                    childSessionID: nil,
                    usage: nil,
                    durationMs: nil
                ))
            ],
            status: .running
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: subagentTurn), .triangleMorph)

        let streamingReplyTurn = AgentTurnRecord(
            userMessage: "hi",
            items: [AgentTurnItem(kind: .thinking(text: "done", isStreaming: false, durationSeconds: 1.0))],
            assistantMarkdown: "Here is the answer",
            thinkingText: "done",
            status: .running
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: streamingReplyTurn), .circleOrbit)

        let thread = AgentThreadRecord(
            title: "Test",
            modelSelection: ModelSelection(provider: .codex, modelID: nil),
            turns: [toolTurn],
            isRunning: true
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: thread), .triangleMorph)

        let analyzingThread = AgentThreadRecord(
            title: "Analyzing",
            modelSelection: ModelSelection(provider: .codex, modelID: nil),
            turns: [waitingTurn],
            isRunning: true
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: analyzingThread), .analyzingMorph)

        let followingThread = AgentThreadRecord(
            title: "Following",
            modelSelection: ModelSelection(provider: .codex, modelID: nil),
            turns: [followingAfterToolTurn],
            isRunning: true
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: followingThread), .circleOrbit)
    }

    func testAlmaDotMatrixLayoutMorphsAndStaysBounded() {
        for phase in AlmaDotIndicatorPhase.allCases {
            let samples = AlmaDotMatrixLayout.samples(from: phase, to: phase, morphProgress: 1.0, time: 1.25)
            XCTAssertEqual(samples.count, AlmaDotMatrixLayout.dotCount)
            for s in samples {
                XCTAssertTrue(s.x.isFinite && s.y.isFinite)
                XCTAssertGreaterThanOrEqual(s.x, -1.25)
                XCTAssertLessThanOrEqual(s.x, 1.25)
                XCTAssertGreaterThanOrEqual(s.y, -1.25)
                XCTAssertLessThanOrEqual(s.y, 1.25)
                XCTAssertGreaterThan(s.radiusScale, 0)
                XCTAssertGreaterThan(s.opacity, 0)
                XCTAssertLessThanOrEqual(s.opacity, 1.0)
            }
        }

        let start = AlmaDotMatrixLayout.samples(from: .circleOrbit, to: .triangleMorph, morphProgress: 0.0, time: 0.5)
        let mid = AlmaDotMatrixLayout.samples(from: .circleOrbit, to: .triangleMorph, morphProgress: 0.5, time: 0.5)
        let end = AlmaDotMatrixLayout.samples(from: .circleOrbit, to: .triangleMorph, morphProgress: 1.0, time: 0.5)
        XCTAssertEqual(mid[0].x, (start[0].x + end[0].x) * 0.5, accuracy: 1e-6)
        XCTAssertEqual(mid[0].y, (start[0].y + end[0].y) * 0.5, accuracy: 1e-6)
    }

    func testAlmaComposerFlowStatePrecedence() {
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: true, pendingInputKind: .approval, isFocused: true, isDropTargeted: true),
            .dropTargeted
        )
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: true, pendingInputKind: .question, isFocused: true, isDropTargeted: false),
            .waitingInput
        )
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: true, pendingInputKind: nil, isFocused: false, isDropTargeted: false),
            .running
        )
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: false, pendingInputKind: nil, isFocused: true, isDropTargeted: false),
            .focused
        )
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: false, pendingInputKind: nil, isFocused: false, isDropTargeted: false),
            .idle
        )
    }

    func testAdaptiveInitialWindowAndVolumeAwareSplit() {
        let lightTurns = (0..<8).map { i in
            AgentTurnRecord(userMessage: "q\(i)", assistantMarkdown: "short \(i)", status: .completed)
        }
        XCTAssertEqual(
            AgentTimelineScrollView.adaptiveInitialWindowTurnCount(for: lightTurns),
            AgentTimelineScrollView.initialWindowTurnCount
        )
        let lightSplit = AgentTimelineScrollView.splitWindowPrefixAndTailCount(for: lightTurns[2..<8])
        XCTAssertEqual(lightSplit.lazyPrefixCount, 0)
        XCTAssertEqual(lightSplit.eagerStartIndex, 0)

        let heavyItems = (0..<40).map { idx in
            AgentTurnItem(
                kind: .toolCall(
                    id: "call-\(idx)",
                    title: "Read file \(idx)",
                    kind: "read",
                    input: "/Users/example/repo/Sources/Dif/File\(idx).swift",
                    output: String(repeating: "x", count: 200),
                    status: .outputAvailable,
                    segmentKey: nil,
                    durationMs: nil
                )
            )
        }
        let megaTurns = (0..<6).map { i in
            AgentTurnRecord(
                userMessage: "mega \(i)",
                items: heavyItems,
                assistantMarkdown: "done \(i)",
                status: .completed
            )
        }
        XCTAssertEqual(AgentTimelineScrollView.adaptiveInitialWindowTurnCount(for: megaTurns), 2)
        let heavySplit = AgentTimelineScrollView.splitWindowPrefixAndTailCount(for: megaTurns[0..<6])
        XCTAssertEqual(heavySplit.lazyPrefixCount, 4)
        XCTAssertEqual(heavySplit.eagerStartIndex, 4)
    }

    func testStickyEagerStartNeverReparentsRowsOnAppend() {
        var naturalCalls = 0
        // Fresh window derives the natural boundary.
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedStickyEagerStartIndex(previousEagerStartIndex: nil, windowRange: 0..<6) {
                naturalCalls += 1
                return 4
            },
            4
        )
        XCTAssertEqual(naturalCalls, 1)
        // Appending turns (window grows at the tail) keeps the previous anchor without recomputing.
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedStickyEagerStartIndex(previousEagerStartIndex: 4, windowRange: 0..<9) {
                naturalCalls += 1
                return 7
            },
            4
        )
        // Loading older turns (window grows at the head) also keeps the anchor.
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedStickyEagerStartIndex(previousEagerStartIndex: 4, windowRange: 0..<9) { 0 },
            4
        )
        XCTAssertEqual(naturalCalls, 1)
        // Eager tail overflow rebases once in a batch, keeping a short tail.
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedStickyEagerStartIndex(
                previousEagerStartIndex: 4,
                windowRange: 0..<17,
                maxEagerTailCount: 12,
                rebasedEagerTailCount: 4
            ) { 0 },
            13
        )
        // Anchor fell outside the window (thread switch / rewind) → re-derive.
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedStickyEagerStartIndex(previousEagerStartIndex: 2, windowRange: 5..<10) { 8 },
            8
        )
    }

    func testTurnRenderWeightAvoidsDoubleCountingAndCollapsedPayloadBloat() {
        let largeThinking = String(repeating: "t", count: 20_000)
        let largeReply = String(repeating: "r", count: 3_000)
        let largeToolInput = String(repeating: "i", count: 15_000)
        let largeToolOutput = String(repeating: "o", count: 8_000)
        let turnItems: [AgentTurnItem] = [
            AgentTurnItem(kind: .thinking(text: largeThinking, isStreaming: false, durationSeconds: 2.0)),
            AgentTurnItem(kind: .toolCall(
                id: "call-big",
                title: "Edit file",
                kind: "edit",
                input: largeToolInput,
                output: largeToolOutput,
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: nil
            )),
            AgentTurnItem(kind: .markdown(text: largeReply))
        ]
        let heavyCollapsedTurns = (0..<4).map { idx in
            AgentTurnRecord(
                userMessage: "turn \(idx)",
                thinkingText: largeThinking,
                items: turnItems,
                assistantMarkdown: largeReply,
                status: .completed
            )
        }

        let weight = AgentTimelineScrollView.turnRenderWeight(heavyCollapsedTurns[0])
        XCTAssertLessThan(weight.chars, 4_000)
        XCTAssertEqual(AgentTimelineScrollView.adaptiveInitialWindowTurnCount(for: heavyCollapsedTurns), 4)

        XCTAssertEqual(
            AgentTimelineScrollView.resolvedInitialWindowTurnCount(
                for: heavyCollapsedTurns,
                rememberedWindowCount: 10
            ),
            4
        )
        let tenTurns = (0..<10).map { i in
            AgentTurnRecord(userMessage: "q\(i)", assistantMarkdown: "a\(i)", status: .completed)
        }
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedInitialWindowTurnCount(
                for: tenTurns,
                rememberedWindowCount: 9
            ),
            9
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolvedInitialWindowTurnCount(
                for: tenTurns,
                rememberedWindowCount: 1
            ),
            AgentTimelineScrollView.initialWindowTurnCount
        )
        XCTAssertEqual(
            AgentTimelineScrollView.adjustedWindowCountForTurnCountChange(
                currentWindowCount: 1,
                oldTurnCount: 1,
                newTurnCount: 2
            ),
            2
        )
        XCTAssertEqual(
            AgentTimelineScrollView.adjustedWindowCountForTurnCountChange(
                currentWindowCount: 6,
                oldTurnCount: 8,
                newTurnCount: 9
            ),
            7
        )

        // Multi-segment historical coding turn with >100 folded tool/thinking items should count by folded footprint.
        var densePreambleItems: [AgentTurnItem] = []
        for idx in 0..<30 {
            densePreambleItems.append(AgentTurnItem(kind: .thinking(text: "step \(idx)", isStreaming: false, durationSeconds: 0.5)))
            densePreambleItems.append(AgentTurnItem(kind: .toolCall(
                id: "dense-\(idx)",
                title: "Read \(idx)",
                kind: "read",
                input: String(repeating: "p", count: 500),
                output: String(repeating: "o", count: 2000),
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: nil
            )))
            if idx % 10 == 0 {
                densePreambleItems.append(AgentTurnItem(kind: .markdown(text: "Checking batch \(idx)")))
            }
        }
        densePreambleItems.append(AgentTurnItem(kind: .markdown(text: "Final summary")))
        let denseFoldedTurns = (0..<4).map { idx in
            AgentTurnRecord(
                userMessage: "dense \(idx)",
                items: densePreambleItems,
                assistantMarkdown: "Final summary",
                status: .completed
            )
        }
        let foldedWeight = AgentTimelineScrollView.turnRenderWeight(denseFoldedTurns[0])
        XCTAssertEqual(foldedWeight.items, 2)
        XCTAssertEqual(AgentTimelineScrollView.adaptiveInitialWindowTurnCount(for: denseFoldedTurns), 4)
    }

    func testHistoricalProcessFoldCollapsesDenseCompletedPreamble() {
        let items: [AgentTurnItem] = [
            AgentTurnItem(kind: .thinking(text: "Step 1", isStreaming: false, durationSeconds: 1.0)),
            AgentTurnItem(kind: .toolCall(id: "c1", title: "Read A", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "Checking next file...")),
            AgentTurnItem(kind: .toolCall(id: "c2", title: "Read B", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "Running build...")),
            AgentTurnItem(kind: .toolCall(id: "c3", title: "Run build", kind: "execute", input: "swift build", output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "All checks passed!"))
        ]
        let segments = AlmaTimelineSegment.group(items, isTurnActive: false, hasAssistantMarkdownFallback: false)
        let fold = AlmaThreadTurnView.deriveHistoricalProcessFold(
            in: segments,
            isTurnActive: false,
            hasFallbackAssistantMarkdown: false
        )
        XCTAssertNotNil(fold)
        XCTAssertEqual(fold?.foldedSegments.count, 5)
        XCTAssertEqual(fold?.trailingSegments.count, 1)
        XCTAssertEqual(fold?.toolCount, 3)

        XCTAssertNil(
            AlmaThreadTurnView.deriveHistoricalProcessFold(
                in: segments,
                isTurnActive: true,
                hasFallbackAssistantMarkdown: false
            )
        )
    }

    func testHistoricalProcessFoldNeverHidesSubstantiveReportBeforeLateFollowUp() {
        let mainReport = """
        ## 二、协议层传递链路分析

        从 `OrchestrationEngine.startTurn` 往下到各个 Driver，当前存在两个断层：

        | 通道 | 当前真实发送结构 |
        | --- | --- |
        | AGY ACP | 先放 1 个整段 text 块 |
        | Codex | 追加 `localImage` 在末尾 |

        如果你觉得这个方案合适，我可以接下来直接帮你实现。
        """
        let addendum = "补充两个刚刚确认到的边界细节：\n1. steer 差异。\n2. Claude 图片大小限制。"

        let items: [AgentTurnItem] = [
            AgentTurnItem(kind: .thinking(text: "Investigating", isStreaming: false, durationSeconds: 1.5)),
            AgentTurnItem(kind: .toolCall(id: "c1", title: "Read Driver A", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "我先去翻一下另一个 Driver 的源码～")),
            AgentTurnItem(kind: .toolCall(id: "c2", title: "Read Driver B", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .toolCall(id: "c3", title: "Read Driver C", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: mainReport)),
            AgentTurnItem(kind: .thinking(text: "Late subagent telemetry arrived.", isStreaming: false, durationSeconds: 3.0)),
            AgentTurnItem(kind: .markdown(text: addendum))
        ]

        let segments = AlmaTimelineSegment.group(items, isTurnActive: false, hasAssistantMarkdownFallback: false)
        let fold = AlmaThreadTurnView.deriveHistoricalProcessFold(
            in: segments,
            isTurnActive: false,
            hasFallbackAssistantMarkdown: false
        )
        XCTAssertNotNil(fold)
        XCTAssertEqual(fold?.foldedSegments.count, 3)
        XCTAssertEqual(fold?.toolCount, 3)
        XCTAssertEqual(fold?.trailingSegments.count, 3)

        if case .item(let firstTrailing)? = fold?.trailingSegments.first,
           case .markdown(let firstText) = firstTrailing.kind {
            XCTAssertEqual(firstText, mainReport)
        } else {
            XCTFail("Expected mainReport to remain visible as first trailing segment")
        }

        // Also ensure a substantive reply followed by a verification tool + short wrap-up is never folded.
        let verifyItems: [AgentTurnItem] = [
            AgentTurnItem(kind: .toolCall(id: "v1", title: "Read A", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "我再确认一下配置～")),
            AgentTurnItem(kind: .toolCall(id: "v2", title: "Read B", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: mainReport)),
            AgentTurnItem(kind: .toolCall(id: "v3", title: "Verify", kind: "execute", input: "swift test", output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "测试已通过。"))
        ]
        let verifySegments = AlmaTimelineSegment.group(verifyItems, isTurnActive: false, hasAssistantMarkdownFallback: false)
        let verifyFold = AlmaThreadTurnView.deriveHistoricalProcessFold(
            in: verifySegments,
            isTurnActive: false,
            hasFallbackAssistantMarkdown: false
        )
        XCTAssertNotNil(verifyFold)
        XCTAssertEqual(verifyFold?.foldedSegments.count, 3)
        XCTAssertEqual(verifyFold?.trailingSegments.count, 3)
    }

    func testHistoricalProcessFoldNeverHidesShortFinalReplyFollowedOnlyByThinkingAndAddendum() {
        let items: [AgentTurnItem] = [
            AgentTurnItem(kind: .toolCall(id: "s1", title: "Read A", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "正在核对细节～")),
            AgentTurnItem(kind: .toolCall(id: "s2", title: "Read B", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "已经全部改好并验证通过了。")),
            AgentTurnItem(kind: .thinking(text: "Late subagent confirmation.", isStreaming: false, durationSeconds: 2.0)),
            AgentTurnItem(kind: .markdown(text: "补充：后台子代理也确认无遗漏。"))
        ]
        let segments = AlmaTimelineSegment.group(items, isTurnActive: false, hasAssistantMarkdownFallback: false)
        let fold = AlmaThreadTurnView.deriveHistoricalProcessFold(
            in: segments,
            isTurnActive: false,
            hasFallbackAssistantMarkdown: false
        )
        XCTAssertNotNil(fold)
        XCTAssertEqual(fold?.foldedSegments.count, 3)
        XCTAssertEqual(fold?.trailingSegments.count, 3)
        if case .item(let firstTrailing)? = fold?.trailingSegments.first,
           case .markdown(let firstText) = firstTrailing.kind {
            XCTAssertEqual(firstText, "已经全部改好并验证通过了。")
        } else {
            XCTFail("Expected short final reply to remain visible outside fold")
        }
    }

    func testToolCallEntryCachesFormattedCommandAndPrewarmsPipeline() {
        let entry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "c-cache",
            title: "run_command",
            kind: "execute",
            input: #"{"CommandLine":"swift build","toolSummary":"Build workspace"}"#,
            output: nil,
            status: .outputAvailable
        )
        XCTAssertTrue(entry.isCommandTool)
        XCTAssertEqual(entry.displayTitle, "Build workspace")
        XCTAssertEqual(entry.displayInput, "swift build")

        let md = """
        Check `Sources/Dif/Package.swift`

        ```swift
        let x = 42
        ```

        ```mermaid
        flowchart LR
            A --> B
        ```
        """
        MarkdownBlockCache.shared.prewarm(markdowns: [md], repoRootPath: nil, mermaidAvailableWidth: 600)
        XCTAssertFalse(MarkdownBlockCache.shared.blocks(for: md).isEmpty)
        if case let .parsed(diagram) = MermaidDiagramParser.inspect("flowchart LR\n    A --> B") {
            XCTAssertGreaterThan(MermaidDiagramView.preferredContentSize(for: diagram).width, 0)
        } else {
            XCTFail("Expected Mermaid diagram to parse")
        }
    }

    @MainActor
    func testBypassCachesInvalidateOnMutationAndSelectRealThreadIsIdempotent() {
        let file1 = TurnChangedFile(path: "Sources/A.swift", statusCode: "M", additions: 3, deletions: 1)
        let file2 = TurnChangedFile(path: "Sources/B.swift", statusCode: "A", additions: 10, deletions: 0)
        var thread = AgentThreadRecord(
            title: "Bypass Cache Test",
            turns: [
                AgentTurnRecord(
                    userMessage: "u1",
                    items: [
                        AgentTurnItem(kind: .subagent(
                            id: "sub-1",
                            title: "Researcher",
                            role: "research",
                            agentType: "research",
                            modelID: nil,
                            status: .running,
                            prompt: nil,
                            resultText: nil,
                            errorMessage: nil,
                            childThreadID: nil,
                            childSessionID: nil,
                            usage: nil,
                            durationMs: nil
                        ))
                    ],
                    assistantMarkdown: "a1",
                    status: .completed,
                    changedFiles: [file1]
                )
            ]
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [thread]
        XCTAssertEqual(vm.aggregatedChangedFiles(for: thread).map(\.path), ["Sources/A.swift"])
        XCTAssertEqual(thread.subagentEntries.first?.status, AgentSubagentStatus.running)
        let layout1 = MinimapTickLayout.build(for: thread.turns, viewportHeight: 600)
        XCTAssertEqual(MinimapTickLayout.build(for: thread.turns, viewportHeight: 600), layout1)

        // Mutate turns -> caches must invalidate cleanly
        thread.turns.append(
            AgentTurnRecord(
                userMessage: "u2",
                items: [
                    AgentTurnItem(kind: .subagent(
                        id: "sub-1",
                        title: "Researcher",
                        role: "research",
                        agentType: "research",
                        modelID: nil,
                        status: .completed,
                        prompt: nil,
                        resultText: "done",
                        errorMessage: nil,
                        childThreadID: nil,
                        childSessionID: nil,
                        usage: nil,
                        durationMs: 120
                    ))
                ],
                assistantMarkdown: "a2",
                status: .completed,
                changedFiles: [file2]
            )
        )
        XCTAssertEqual(vm.aggregatedChangedFiles(for: thread).map(\.path), ["Sources/A.swift", "Sources/B.swift"])
        XCTAssertEqual(thread.subagentEntries.first?.status, AgentSubagentStatus.completed)
        let layout2 = MinimapTickLayout.build(for: thread.turns, viewportHeight: 600)
        XCTAssertNotEqual(layout1, layout2)

        // Idempotent thread re-selection must not bump composerUndoResetToken
        vm.selectRealThread(thread.id)
        let tokenAfterFirst = vm.composerUndoResetToken
        vm.selectRealThread(thread.id)
        XCTAssertEqual(vm.composerUndoResetToken, tokenAfterFirst)
    }

    @MainActor
    func testSubagentPreviewPresentationsAndFullOpenResolution() {
        let parentID = UUID()
        let childID = UUID()
        let childThread = AgentThreadRecord(
            id: childID,
            title: "Worktree 状态流研究员",
            origin: .subagent,
            parentThreadID: parentID,
            subagentMetadata: AgentSubagentMetadata(
                providerSubagentID: "sub-flow",
                agentType: "research",
                role: "Worktree 状态流研究员",
                modelID: "gemini-4-hydrogen-tiered-high",
                status: .completed,
                resultText: "### 结论\n\n已完成分析。"
            )
        )
        let parentThread = AgentThreadRecord(
            id: parentID,
            title: "Main Thread",
            origin: .chat,
            turns: [
                AgentTurnRecord(
                    userMessage: "investigate",
                    items: [
                        AgentTurnItem(kind: .subagent(
                            id: "sub-flow",
                            title: "Worktree 状态流研究员",
                            role: "research",
                            agentType: "research",
                            modelID: "gemini-4-hydrogen-tiered-high",
                            status: .completed,
                            prompt: "check worktree flow",
                            resultText: "### 结论\n\n已完成分析。",
                            errorMessage: nil,
                            childThreadID: nil,
                            childSessionID: "sess-1",
                            usage: nil,
                            durationMs: 420
                        ))
                    ],
                    assistantMarkdown: "done",
                    status: .completed
                )
            ]
        )

        let vm = AgentWorkspaceViewModel()
        vm.threads = [parentThread, childThread]
        var openedFullID: UUID?
        vm.onOpenSubagentThread = { openedFullID = $0 }

        guard let topEntry = parentThread.subagentEntries.first else {
            return XCTFail("Expected parentThread.subagentEntries to contain sub-flow")
        }
        vm.presentSubagentSessionPreview(from: topEntry, parentThread: parentThread)
        XCTAssertEqual(vm.activeSubagentPreview?.mode, .session)
        XCTAssertEqual(vm.activeSubagentPreview?.childThreadID, childID)
        XCTAssertEqual(vm.activeSubagentPreview?.subagentID, "sub-flow")

        let cardEntry = AlmaTimelineSegment.SubagentEntry(
            itemID: UUID(),
            subagentID: "sub-flow",
            title: "Worktree 状态流研究员",
            role: "research",
            agentType: "research",
            modelID: "gemini-4-hydrogen-tiered-high",
            status: .completed,
            prompt: "check worktree flow",
            resultText: "### 结论\n\n已完成分析。",
            errorMessage: nil,
            childThreadID: nil,
            childSessionID: "sess-1",
            usage: nil,
            durationMs: 420
        )
        vm.presentSubagentResultPreview(from: cardEntry, parentThread: parentThread)
        XCTAssertEqual(vm.activeSubagentPreview?.mode, .result)
        XCTAssertEqual(vm.activeSubagentPreview?.resultText, "### 结论\n\n已完成分析。")

        vm.presentSubagentSessionPreview(from: cardEntry, parentThread: parentThread)
        XCTAssertEqual(vm.activeSubagentPreview?.mode, .session)

        vm.openFullSubagentThread(childID)
        XCTAssertNil(vm.activeSubagentPreview)
        XCTAssertEqual(openedFullID, childID)
    }

    @MainActor
    func testSubagentPreviewDismissPriorityInCloseActiveSession() {
        let vm = AgentWorkspaceViewModel()
        vm.activeSubagentPreview = AgentSubagentPreviewTarget(
            mode: .result,
            parentThreadID: nil,
            subagentID: "sub-1",
            childThreadID: nil,
            childSessionID: nil,
            title: "Researcher",
            role: "research",
            agentType: "research",
            modelID: nil,
            status: .completed,
            prompt: nil,
            resultText: "**Result**",
            errorMessage: nil,
            usage: nil,
            durationMs: nil,
            repoRootPath: nil
        )
        vm.activeImagePreview = AgentImageLightboxTarget(
            attachments: [ChatAttachment(kind: .image, name: "shot.png", path: "/tmp/shot.png")],
            initialIndex: 0
        )

        XCTAssertEqual(vm.closeActiveSession(), .closedImagePreview)
        XCTAssertNil(vm.activeImagePreview)
        XCTAssertNotNil(vm.activeSubagentPreview)

        XCTAssertEqual(vm.closeActiveSession(), .closedSubagentPreview)
        XCTAssertNil(vm.activeSubagentPreview)
    }

    func testCoalesceVisibleBlocksMergesConsecutiveActiveToolsIntoSingleGlassPanel() {
        let tool1 = AgentTurnItem(kind: .toolCall(
            id: "c1",
            title: "搜索 GlassPanelModifier 实现",
            kind: "execute",
            input: "rg GlassPanelModifier Sources",
            output: "ok",
            status: .outputAvailable,
            segmentKey: "execute",
            durationMs: 120
        ))
        let tool2 = AgentTurnItem(kind: .toolCall(
            id: "c2",
            title: "查看 pinned footer 显示条件",
            kind: "execute",
            input: "rg pinnedFooter Sources",
            output: nil,
            status: .inputAvailable,
            segmentKey: "execute",
            durationMs: nil
        ))
        let approvalTool = AgentTurnItem(kind: .toolCall(
            id: "c3",
            title: "Run destructive command",
            kind: "execute",
            input: "rm -rf build",
            output: nil,
            status: .approvalRequested,
            segmentKey: "execute",
            durationMs: nil
        ))
        let tool4 = AgentTurnItem(kind: .toolCall(
            id: "c4",
            title: "Read summary",
            kind: "read",
            input: nil,
            output: "text",
            status: .outputAvailable,
            segmentKey: "read",
            durationMs: 20
        ))

        let segments = AlmaTimelineSegment.group([tool1, tool2, approvalTool, tool4], isTurnActive: true)
        let blocks = AlmaTimelineSegment.coalesceVisibleBlocks(from: segments)

        XCTAssertEqual(blocks.count, 3)
        guard case let .activeToolPanel(panelID, entries) = blocks[0] else {
            return XCTFail("Expected consecutive active tools to coalesce into one .activeToolPanel, got \(blocks[0])")
        }
        XCTAssertEqual(panelID, "active-tool-panel-\(tool1.id.uuidString)")
        XCTAssertEqual(entries.map(\.callID), ["c1", "c2"])

        guard case .segment(.item(let pending)) = blocks[1], pending.id == approvalTool.id else {
            return XCTFail("Expected approval-pending tool call to remain a separate segment")
        }

        guard case let .activeToolPanel(secondPanelID, secondEntries) = blocks[2] else {
            return XCTFail("Expected trailing tool call to render in its own .activeToolPanel")
        }
        XCTAssertEqual(secondPanelID, "active-tool-panel-\(tool4.id.uuidString)")
        XCTAssertEqual(secondEntries.map(\.callID), ["c4"])
    }

    @MainActor
    func testThinkingBlockTrimsTrailingBlankLinesAndMatchesHeight() {
        XCTAssertEqual(
            AlmaThinkingBlockView.normalizedDisplayText("\n\nFirst paragraph.\n\nSecond paragraph.\n\n"),
            "First paragraph.\n\nSecond paragraph."
        )
        XCTAssertEqual(
            AlmaThinkingBlockView.normalizedDisplayText("Single thought   \n  \n"),
            "Single thought"
        )

    }

    func testCollectTailMarkdownsAvoidsDoubleCollectingAndSkipsFoldedPreamble() {
        var denseItems: [AgentTurnItem] = []
        for idx in 0..<12 {
            denseItems.append(AgentTurnItem(kind: .thinking(text: "step \(idx)", isStreaming: false, durationSeconds: 0.4)))
            denseItems.append(AgentTurnItem(kind: .toolCall(
                id: "t-\(idx)",
                title: "Read file \(idx)",
                kind: "read",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 10
            )))
            if idx == 4 {
                denseItems.append(AgentTurnItem(kind: .markdown(text: "Checking intermediate step")))
            }
        }
        let finalReply = "## Final Report\n\nAll checks passed cleanly."
        denseItems.append(AgentTurnItem(kind: .markdown(text: finalReply)))

        let structuredTurn = AgentTurnRecord(
            userMessage: "Run checks",
            items: denseItems,
            assistantMarkdown: "Checking intermediate step\n\n\(finalReply)",
            status: .completed
        )
        let fallbackTurn = AgentTurnRecord(
            userMessage: "Fallback turn",
            items: [],
            assistantMarkdown: "Legacy fallback markdown body",
            status: .completed
        )
        let thread = AgentThreadRecord(
            title: "Prewarm dedupe test",
            turns: [fallbackTurn, structuredTurn]
        )

        let collected = AgentTimelineScrollView.collectTailMarkdowns(for: thread, windowCount: 2)
        XCTAssertEqual(collected, ["Legacy fallback markdown body", finalReply])
    }

    func testSplitWindowPrefixAndTailCountRespectsBudgetBeyondThreshold() {
        let heavyItems = (0..<30).map { idx in
            AgentTurnItem(kind: .toolCall(
                id: "heavy-\(idx)",
                title: "Read \(idx)",
                kind: "read",
                input: nil,
                output: "x",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: nil
            ))
        }
        let heavyTurns = (0..<32).map { i in
            AgentTurnRecord(userMessage: "heavy \(i)", items: heavyItems, assistantMarkdown: "reply \(i)", status: .completed)
        }
        let heavySplit = AgentTimelineScrollView.splitWindowPrefixAndTailCount(for: heavyTurns[0..<32])
        XCTAssertEqual(heavySplit.lazyPrefixCount, 30)
        XCTAssertEqual(heavySplit.eagerStartIndex, 30)

        let lightTurns = (0..<32).map { i in
            AgentTurnRecord(userMessage: "q\(i)", assistantMarkdown: "a\(i)", status: .completed)
        }
        let lightSplit = AgentTimelineScrollView.splitWindowPrefixAndTailCount(for: lightTurns[0..<32])
        XCTAssertEqual(lightSplit.lazyPrefixCount, 24)
        XCTAssertEqual(lightSplit.eagerStartIndex, 24)
    }

    @MainActor
    func testTimelineScrollMemoryOnlyPersistsUnsettledIdleThreads() {
        let vm = AgentWorkspaceViewModel()
        let activeThread = AgentThreadRecord(title: "Active", isRunning: false, settledOverride: .active)
        var runningThread = activeThread
        runningThread.isRunning = true
        var settledThread = activeThread
        settledThread.settledOverride = .settled
        var archivedThread = activeThread
        archivedThread.isArchived = true

        XCTAssertTrue(AgentTimelineScrollView.isScrollMemoryEligible(for: activeThread))
        XCTAssertFalse(AgentTimelineScrollView.isScrollMemoryEligible(for: runningThread))
        XCTAssertFalse(AgentTimelineScrollView.isScrollMemoryEligible(for: settledThread))
        XCTAssertFalse(AgentTimelineScrollView.isScrollMemoryEligible(for: archivedThread))

        let savedMid = AgentWorkspaceViewModel.TimelineScrollMemory(offsetY: 640, wasAtBottom: false)
        vm.threads = [activeThread]
        vm.recordTimelineScrollMemory(savedMid, for: activeThread.id)
        XCTAssertTrue(AgentTimelineScrollView.shouldRestoreSavedScroll(for: activeThread, memory: vm.timelineScrollMemoryByThreadID[activeThread.id], hasTimelineJump: false))
        XCTAssertFalse(AgentTimelineScrollView.shouldRestoreSavedScroll(for: activeThread, memory: vm.timelineScrollMemoryByThreadID[activeThread.id], hasTimelineJump: true))
        XCTAssertFalse(AgentTimelineScrollView.shouldRestoreSavedScroll(for: settledThread, memory: vm.timelineScrollMemoryByThreadID[activeThread.id], hasTimelineJump: false))

        vm.clearTimelineScrollMemory(for: activeThread.id)
        XCTAssertNil(vm.timelineScrollMemoryByThreadID[activeThread.id])
    }

    func testHistoricalProcessFoldFoldsIntermediateNarrationFollowedByTools() {
        let items: [AgentTurnItem] = [
            AgentTurnItem(kind: .thinking(text: "Step 1", isStreaming: false, durationSeconds: 1.0)),
            AgentTurnItem(kind: .toolCall(id: "c1", title: "Read A", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "三路并行排查正在进行中，等结果返回后我就立刻针对真实长会话做耗时实测。\n\n第一路已经返回了，我继续等另外两路汇总结果再动手改代码。")),
            AgentTurnItem(kind: .toolCall(id: "c2", title: "Read B", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .toolCall(id: "c3", title: "Read C", kind: "read", input: nil, output: "ok", status: .outputAvailable, segmentKey: nil, durationMs: nil)),
            AgentTurnItem(kind: .markdown(text: "### 最终总结\n\n所有问题都已经处理完成。"))
        ]
        let segments = AlmaTimelineSegment.group(items, isTurnActive: false, hasAssistantMarkdownFallback: false)
        let fold = AlmaThreadTurnView.deriveHistoricalProcessFold(
            in: segments,
            isTurnActive: false,
            hasFallbackAssistantMarkdown: false
        )
        XCTAssertNotNil(fold)
        XCTAssertEqual(fold?.trailingSegments.count, 1)
        XCTAssertEqual(fold?.toolCount, 3)
    }

    func testFastEqualityDetectsMutationsWhileShortCircuitingIdenticalStorage() {
        let turnA = AgentTurnRecord(
            userMessage: "hello",
            items: [AgentTurnItem(kind: .markdown(text: "reply"))],
            assistantMarkdown: "reply",
            status: .completed
        )
        let turnCopy = turnA
        var turnEdited = turnA
        turnEdited.assistantMarkdown = "reply updated"

        XCTAssertTrue(arraysShareIdenticalStorage(turnA.items, turnCopy.items))
        XCTAssertTrue(turnsEqualFast(turnA, turnCopy))
        XCTAssertFalse(turnsEqualFast(turnA, turnEdited))

        let threadA = AgentThreadRecord(title: "T", turns: [turnA])
        let threadCopy = threadA
        var threadUnread = threadA
        threadUnread.hasUnread = true
        XCTAssertTrue(threadsEqualFast(threadA, threadCopy))
        XCTAssertFalse(threadsEqualFast(threadA, threadUnread))
    }

    func testItemFingerprintDetectsSubagentUsagePromptErrorAndEqualLengthContentEdits() {
        let fixedID = UUID()
        let usageA = MessageTraceUsage(inputTokens: 100, outputTokens: 20, toolCallsCount: 1, stepsCount: 1)
        let usageB = MessageTraceUsage(inputTokens: 250, outputTokens: 80, toolCallsCount: 2, stepsCount: 2)

        let subA = AgentTurnItem(
            id: fixedID,
            kind: .subagent(
                id: "sub-1",
                title: "Worker",
                role: "verifier",
                agentType: "codex",
                modelID: "gpt-5",
                status: .completed,
                prompt: "check alpha",
                resultText: String(repeating: "a", count: 30) + "OLD" + String(repeating: "z", count: 30),
                errorMessage: nil,
                childThreadID: nil,
                childSessionID: nil,
                usage: usageA,
                durationMs: 1200
            )
        )
        let subUsageChanged = AgentTurnItem(
            id: fixedID,
            kind: .subagent(
                id: "sub-1",
                title: "Worker",
                role: "verifier",
                agentType: "codex",
                modelID: "gpt-5",
                status: .completed,
                prompt: "check alpha",
                resultText: String(repeating: "a", count: 30) + "OLD" + String(repeating: "z", count: 30),
                errorMessage: nil,
                childThreadID: nil,
                childSessionID: nil,
                usage: usageB,
                durationMs: 1200
            )
        )
        let subMidResultChanged = AgentTurnItem(
            id: fixedID,
            kind: .subagent(
                id: "sub-1",
                title: "Worker",
                role: "verifier",
                agentType: "codex",
                modelID: "gpt-5",
                status: .completed,
                prompt: "check alpha",
                resultText: String(repeating: "a", count: 30) + "NEW" + String(repeating: "z", count: 30),
                errorMessage: nil,
                childThreadID: nil,
                childSessionID: nil,
                usage: usageA,
                durationMs: 1200
            )
        )
        XCTAssertNotEqual(AlmaTimelineSegment.ItemFingerprint(subA), AlmaTimelineSegment.ItemFingerprint(subUsageChanged))
        XCTAssertNotEqual(AlmaTimelineSegment.ItemFingerprint(subA), AlmaTimelineSegment.ItemFingerprint(subMidResultChanged))

        // GroupCache must return updated usage rather than stale cached subagent segment.
        let groupedA = AlmaTimelineSegment.group([subA], isTurnActive: false)
        let groupedB = AlmaTimelineSegment.group([subUsageChanged], isTurnActive: false)
        if case let .subagentGroup(_, entriesA) = groupedA.first,
           case let .subagentGroup(_, entriesB) = groupedB.first {
            XCTAssertEqual(entriesA.first?.usage?.outputTokens, 20)
            XCTAssertEqual(entriesB.first?.usage?.outputTokens, 80)
        } else {
            XCTFail("Expected subagentGroup segments")
        }

        // Equal-length toolCall output mutation must invalidate ItemFingerprint.
        let toolA = AgentTurnItem(
            id: fixedID,
            kind: .toolCall(id: "c1", title: "bash", kind: "execute", input: "echo", output: "aaaa", status: .outputAvailable, segmentKey: nil, durationMs: 10)
        )
        let toolB = AgentTurnItem(
            id: fixedID,
            kind: .toolCall(id: "c1", title: "bash", kind: "execute", input: "echo", output: "bbbb", status: .outputAvailable, segmentKey: nil, durationMs: 10)
        )
        XCTAssertNotEqual(AlmaTimelineSegment.ItemFingerprint(toolA), AlmaTimelineSegment.ItemFingerprint(toolB))

        // Equal-length mid-string markdown & thinking mutations must invalidate ItemFingerprint.
        let prefix = String(repeating: "P", count: 30)
        let suffix = String(repeating: "S", count: 30)
        let mdA = AgentTurnItem(id: fixedID, kind: .markdown(text: prefix + "111" + suffix))
        let mdB = AgentTurnItem(id: fixedID, kind: .markdown(text: prefix + "222" + suffix))
        XCTAssertNotEqual(AlmaTimelineSegment.ItemFingerprint(mdA), AlmaTimelineSegment.ItemFingerprint(mdB))

        let thA = AgentTurnItem(id: fixedID, kind: .thinking(text: prefix + "AAA" + suffix, isStreaming: false, durationSeconds: 1.0))
        let thB = AgentTurnItem(id: fixedID, kind: .thinking(text: prefix + "BBB" + suffix, isStreaming: false, durationSeconds: 1.0))
        XCTAssertNotEqual(AlmaTimelineSegment.ItemFingerprint(thA), AlmaTimelineSegment.ItemFingerprint(thB))

        // RuntimeRequest detail & question edits must invalidate ItemFingerprint.
        let reqA = AgentTurnItem(
            id: fixedID,
            kind: .runtimeRequest(
                requestID: "r1",
                title: "Confirm",
                detail: "alpha",
                questions: [UserInputQuestion(id: "q1", header: "H", question: "Old?", options: [.init(label: "Yes")])],
                resolution: nil
            )
        )
        let reqB = AgentTurnItem(
            id: fixedID,
            kind: .runtimeRequest(
                requestID: "r1",
                title: "Confirm",
                detail: "omega",
                questions: [UserInputQuestion(id: "q1", header: "H", question: "New?", options: [.init(label: "Yes")])],
                resolution: nil
            )
        )
        XCTAssertNotEqual(AlmaTimelineSegment.ItemFingerprint(reqA), AlmaTimelineSegment.ItemFingerprint(reqB))
    }

    @MainActor
    func testAlmaOrbSamplerCoversAllNineStatesWithFiniteSortedGeometry() {
        var dots: [AlmaOrbSampler.Dot] = []
        var segments: [AlmaOrbSampler.Segment] = []

        for state in AlmaOrbState.allCases {
            for orbSize in [24.0, 64.0] {
                for rawTime in [-3.7, -0.05, 1.25] {
                    AlmaOrbSampler.sample(state: state, size: orbSize, rawTime: rawTime, dots: &dots, segments: &segments)
                    XCTAssertFalse(dots.isEmpty, "Expected non-empty dots for orb state \(state) at rawTime=\(rawTime)")
                    for idx in dots.indices {
                        XCTAssertTrue(dots[idx].x.isFinite && dots[idx].y.isFinite && dots[idx].z.isFinite)
                        XCTAssertGreaterThan(dots[idx].r, 0)
                        if idx > 0 {
                            XCTAssertLessThanOrEqual(dots[idx - 1].z, dots[idx].z + 1e-9)
                        }
                    }
                    if state == .connecting && orbSize >= 64 {
                        XCTAssertFalse(segments.isEmpty, "Expected network segments for .connecting/.web orb")
                    }
                }
            }
        }
    }

    func testAlmaFlatActivityPhaseGroupingAndToolPresentation() {
        let readEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "t1",
            title: "Read Sources/Dif/App/Store.swift",
            kind: "read",
            input: nil,
            output: "ok",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 12,
            createdAt: Date()
        )
        let grepEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "t2",
            title: "Grep AlmaWorkingDotGrid",
            kind: "search",
            input: nil,
            output: "hits",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 20,
            createdAt: Date()
        )
        let editEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "t3",
            title: "Edit Sources/Dif/UI/Theme.swift",
            kind: "edit",
            input: #"{"old_string":"a\nb","new_string":"a\nb\nc\nd"}"#,
            output: "updated",
            status: .outputAvailable,
            segmentKey: nil,
            durationMs: 30,
            createdAt: Date()
        )
        let steps: [AlmaTimelineSegment.ActivityStep] = [
            .thinking(itemID: UUID(), text: "Inspecting theme", durationSeconds: 2.0),
            .toolCall(readEntry),
            .toolCall(grepEntry),
            .toolCall(editEntry),
        ]
        let phases = AlmaFlatActivityPhase.group(steps: steps)
        XCTAssertEqual(phases.map(\.kind), [.thinking, .exploring, .making])
        XCTAssertEqual(phases[1].steps.count, 2)

        let editRow = AlmaToolRowPresentation.build(from: editEntry, repoRootPath: nil)
        XCTAssertEqual(editRow.plusLines, 4)
        XCTAssertEqual(editRow.minusLines, 2)
        XCTAssertFalse(editRow.isRunning)
        XCTAssertFalse(editRow.isError)
    }

    @MainActor
    func testCoalescedMarkdownProseAndFlatTurnRenderCleanly() {
        let md = """
        # Title

        Paragraph one with **bold** and `code`.

        - Item 1
        - Item 2

        ```swift
        let x = 1
        ```

        Closing note.
        """
        let blocks = MarkdownDocumentParser.parse(md)
        let segments = MarkdownCoalescedSegment.build(from: blocks)
        XCTAssertEqual(segments.count, 3)
        if case let .prose(firstBlocks, _) = segments[0] {
            XCTAssertEqual(firstBlocks.count, 3)
        } else {
            XCTFail("Expected leading prose segment")
        }
        if case let .standalone(codeBlock, _) = segments[1], case .codeBlock = codeBlock {
            // Expected
        } else {
            XCTFail("Expected middle codeBlock segment")
        }

        let host = NSHostingView(
            rootView: AlmaMarkdownView(markdown: md, repoRootPath: nil, isStreaming: false)
                .environment(\.almaCoalescedProse, true)
                .environment(\.almaUseFlatSurface, true)
                .environment(\.almaMarkdownMaxWidth, 540)
                .frame(width: 540)
        )
        host.frame = NSRect(x: 0, y: 0, width: 540, height: 800)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 40)

        func collectTVs(_ v: NSView) -> [AlmaSelectableMarkdownText.SelectableTextView] {
            var out: [AlmaSelectableMarkdownText.SelectableTextView] = []
            if let tv = v as? AlmaSelectableMarkdownText.SelectableTextView { out.append(tv) }
            for sub in v.subviews { out += collectTVs(sub) }
            return out
        }
        // Only 2 coalesced prose NSTextViews + 1 code block NSTextView instead of separate NSTextViews per heading, paragraph, and list item.
        XCTAssertEqual(collectTVs(host).count, 3)

        // Nested code block inside blockquote must stay standalone so it is never dropped.
        let nestedMd = """
        Intro line.

        > Quoted text before code.
        >
        > ```swift
        > let nestedCode = 42
        > ```

        - First list item
        - Tenth item placeholder

        Tail paragraph.
        """
        let nestedBlocks = MarkdownDocumentParser.parse(nestedMd)
        let nestedSegments = MarkdownCoalescedSegment.build(from: nestedBlocks)
        XCTAssertEqual(nestedSegments.count, 3)
        if case let .standalone(bqBlock, _) = nestedSegments[1], case .blockquote = bqBlock {
            // Expected
        } else {
            XCTFail("Expected blockquote containing codeBlock to remain standalone")
        }

        // Plain-text resolver for coalesced prose segments must match NSTextStorage string UTF-16 length exactly.
        let complexProseBlocks = MarkdownDocumentParser.parse("""
        ## Section Heading

        > Outer quote
        >
        > > Inner nested quote

        10. Tenth ordered item
        - [x] Done task
        - Bullet with line<br>break

        ---

        Final paragraph.
        """)
        var unresolved: [String] = []
        let builtAttr = MarkdownCoalescedProseBuilder.build(
            blocks: complexProseBlocks,
            repoRootPath: nil,
            fontSize: 13.5,
            typography: MarkdownTypographyStyle.current(fontSizeOverride: 13.5),
            colorScheme: .light,
            preferCachedLinks: false,
            unresolvedLinkSources: &unresolved
        )
        let plain = MarkdownCoalescedProseBuilder.plainText(for: complexProseBlocks, repoRootPath: nil)
        XCTAssertEqual(plain, builtAttr.string)

        // Trailing H2 heading must reserve extra bottom height for its divider beyond tight glyph height.
        let headingOnlyBlocks = MarkdownDocumentParser.parse("## Trailing Heading")
        let headingKey = MarkdownCoalescedProseKey(
            blocksHash: 42,
            blockCount: headingOnlyBlocks.count,
            repoRootPath: nil,
            fontSizeCentis: 1350,
            colorScheme: .light,
            typography: MarkdownTypographyStyle.current(fontSizeOverride: 13.5),
            asyncLinkRevision: 0
        )
        var headingUnresolved: [String] = []
        let headingAttr = MarkdownCoalescedProseBuilder.build(
            blocks: headingOnlyBlocks,
            repoRootPath: nil,
            fontSize: 13.5,
            typography: MarkdownTypographyStyle.current(fontSizeOverride: 13.5),
            colorScheme: .light,
            preferCachedLinks: false,
            unresolvedLinkSources: &headingUnresolved
        )
        let dividerMeasured = MarkdownCoalescedProseCache.shared.measure(
            headingAttr,
            key: headingKey,
            maxWidth: 400,
            allowCache: false
        )
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        let ts = NSTextStorage(attributedString: headingAttr)
        ts.addLayoutManager(lm)
        lm.addTextContainer(tc)
        lm.ensureLayout(for: tc)
        let lastGlyphRange = lm.glyphRange(forCharacterRange: NSRange(location: 0, length: headingAttr.length), actualCharacterRange: nil)
        let usedLine = lm.lineFragmentUsedRect(forGlyphAt: NSMaxRange(lastGlyphRange) - 1, effectiveRange: nil)
        XCTAssertGreaterThanOrEqual(dividerMeasured.height, usedLine.maxY + 2.75)

        // Sibling nested blockquotes inside one outer blockquote must get distinct inner layer IDs.
        let siblingQuoteBlocks = MarkdownDocumentParser.parse("""
        > Outer one
        >
        > > Inner A
        >
        > Outer two
        >
        > > Inner B
        """)
        let siblingAttr = MarkdownCoalescedProseBuilder.build(
            blocks: siblingQuoteBlocks,
            repoRootPath: nil,
            fontSize: 13.5,
            typography: MarkdownTypographyStyle.current(fontSizeOverride: 13.5),
            colorScheme: .light,
            preferCachedLinks: false,
            unresolvedLinkSources: &headingUnresolved
        )
        var stripeValues: [String] = []
        siblingAttr.enumerateAttribute(.almaBlockquoteStripe, in: NSRange(location: 0, length: siblingAttr.length), options: []) { val, _, _ in
            if let s = val as? String { stripeValues.append(s) }
        }
        let innerLayers = Set(stripeValues.compactMap { $0.split(separator: ",").dropFirst().first.map(String.init) })
        XCTAssertEqual(innerLayers.count, 2, "Two sibling nested blockquotes must not share an inner stripe ID")

        // Changed files 3-row cutoff helper
        let manyFiles = (1...20).map {
            TurnChangedFile(path: "Sources/Feature/ModuleFileNumber\($0).swift", statusCode: "M", additions: 5, deletions: 2)
        }
        let cutoff = AlmaFlatTurnView.changedFilesThreeRowLimit(files: manyFiles, availableWidth: 420)
        XCTAssertGreaterThan(cutoff, 0)
        XCTAssertLessThan(cutoff, manyFiles.count)

        // Flat timeline initial window accommodates normal multi-turn history instead of capping to 2 turns
        let heavyTurns = (1...10).map { idx in
            AgentTurnRecord(
                userMessage: "Turn \(idx)",
                assistantMarkdown: String(repeating: "Line ", count: 1_500),
                status: .completed
            )
        }
        let legacyWindow = AgentTimelineScrollView.resolvedInitialWindowTurnCount(
            for: heavyTurns,
            rememberedWindowCount: nil,
            isFlatAlmaMode: false
        )
        let flatWindow = AgentTimelineScrollView.resolvedInitialWindowTurnCount(
            for: heavyTurns,
            rememberedWindowCount: nil,
            isFlatAlmaMode: true
        )
        XCTAssertLessThanOrEqual(legacyWindow, 6)
        XCTAssertEqual(flatWindow, 10)

        // Analyzing waiting state maps to morph dot orb (circle <-> triangle <-> square) & smooth UTF-8 alignment never splits CJK/emoji
        XCTAssertEqual(AlmaOrbActivityKind.analyzing.state, .shaping)
        XCTAssertEqual(AlmaOrbState.shaping.mode, .morph)
        var circleDots: [AlmaOrbSampler.Dot] = []
        var morphSegs: [AlmaOrbSampler.Segment] = []
        AlmaOrbSampler.sample(state: .shaping, size: 20, rawTime: 0.2, dots: &circleDots, segments: &morphSegs)
        var triDots: [AlmaOrbSampler.Dot] = []
        AlmaOrbSampler.sample(state: .shaping, size: 20, rawTime: 2.5, dots: &triDots, segments: &morphSegs)
        XCTAssertFalse(circleDots.isEmpty)
        XCTAssertEqual(circleDots.count, triDots.count)
        XCTAssertTrue(zip(circleDots, triDots).contains { abs($0.x - $1.x) > 0.2 || abs($0.y - $1.y) > 0.2 })

        // Inline code spans carry `.almaInlineCodeChip` attribute for rounded pill rendering & slate-tinted drawing
        let inlineCodeBlocks = MarkdownDocumentParser.parse("Call `reattachAtBottomFromUserScroll` here.")
        var inlineCodeUnresolved: [String] = []
        let inlineCodeAttr = MarkdownCoalescedProseBuilder.build(
            blocks: inlineCodeBlocks,
            repoRootPath: nil,
            fontSize: 13.5,
            typography: MarkdownTypographyStyle.current(fontSizeOverride: 13.5),
            colorScheme: .dark,
            preferCachedLinks: false,
            unresolvedLinkSources: &inlineCodeUnresolved
        )
        let codeNS = inlineCodeAttr.string as NSString
        let codeRange = codeNS.range(of: "reattachAtBottomFromUserScroll")
        XCTAssertNotEqual(codeRange.location, NSNotFound)
        XCTAssertNotNil(inlineCodeAttr.attribute(.almaInlineCodeChip, at: codeRange.location, effectiveRange: nil))

        // AlmaShimmerText, AlmaUserMessageEntryModifier & AlmaComposerSendRecoilModifier render cleanly in flat surface env
        let bubbleShape = UnevenRoundedRectangle(
            topLeadingRadius: 22,
            bottomLeadingRadius: 22,
            bottomTrailingRadius: 22,
            topTrailingRadius: 5,
            style: .continuous
        )
        let shimmerAndEntryHost = NSHostingView(
            rootView: VStack(spacing: 8) {
                HStack {
                    AlmaShimmerText(text: "Run command", isActive: true)
                    AlmaShimmerText(text: "echo hi", isActive: false, inactiveColor: .difRemoved, lineLimit: 1, truncationMode: .middle)
                }
                Text("Hello Alma")
                    .padding(10)
                    .modifier(AlmaUserMessageEntryModifier(shouldAnimate: true, bubbleShape: bubbleShape))
                    .almaComposerSendRecoil(trigger: 1, cornerRadius: 16)
            }
            .environment(\.almaUseFlatSurface, true)
            .environment(\.almaAnimationsPaused, true)
            .frame(width: 420, height: 220)
        )
        shimmerAndEntryHost.frame = NSRect(x: 0, y: 0, width: 420, height: 220)
        shimmerAndEntryHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(shimmerAndEntryHost.fittingSize.height, 10)
    }

    func testFlatModeTurnRenderWeightAccountsForExpandedBlocksAndSkipsLegacyFold() {
        var items: [AgentTurnItem] = []
        for idx in 0..<30 {
            items.append(AgentTurnItem(kind: .toolCall(
                id: "call-\(idx)",
                title: "Read File\(idx).swift",
                kind: "read",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 12
            )))
            items.append(AgentTurnItem(kind: .markdown(text: "Checked step \(idx).")))
        }
        items.append(AgentTurnItem(kind: .markdown(text: "# Final Summary\n\nAll \(30) files checked and verified.")))

        let interleavedTurn = AgentTurnRecord(
            userMessage: "Check everything",
            items: items,
            assistantMarkdown: "# Final Summary\n\nAll 30 files checked and verified.",
            status: .completed
        )

        let legacyWeight = AgentTimelineScrollView.turnRenderWeight(interleavedTurn, isFlatAlmaMode: false)
        let flatWeight = AgentTimelineScrollView.turnRenderWeight(interleavedTurn, isFlatAlmaMode: true)
        XCTAssertLessThan(legacyWeight.items, 10)
        XCTAssertGreaterThanOrEqual(flatWeight.items, 60)

        let heavyTurns = (0..<8).map { _ in interleavedTurn }
        let flatSplit = AgentTimelineScrollView.splitWindowPrefixAndTailCount(
            for: heavyTurns[0..<8],
            isFlatAlmaMode: true
        )
        XCTAssertEqual(flatSplit.lazyPrefixCount, 6)
        XCTAssertEqual(flatSplit.eagerStartIndex, 6)
    }

    func testAlmaMinimapLayoutOneTickPerTurnNormalizationAndRailScroll() {
        let shortTurn = AgentTurnRecord(userMessage: "hi", assistantMarkdown: "ok", status: .completed)
        let midTurn = AgentTurnRecord(
            userMessage: String(repeating: "u", count: 50),
            assistantMarkdown: String(repeating: "a", count: 250),
            status: .completed
        )
        let longTurn = AgentTurnRecord(
            userMessage: String(repeating: "u", count: 100),
            assistantMarkdown: String(repeating: "b", count: 900),
            status: .completed
        )

        let layout = MinimapTickLayout.build(for: [shortTurn, midTurn, longTurn], viewportHeight: 700)
        XCTAssertEqual(layout.ticks.count, 3)
        XCTAssertEqual(layout.ticks[0].baseWidth, MinimapTickLayout.minTickWidth, accuracy: 0.001)
        XCTAssertEqual(layout.ticks[2].baseWidth, MinimapTickLayout.maxTickWidth, accuracy: 0.001)
        XCTAssertGreaterThan(layout.ticks[1].baseWidth, layout.ticks[0].baseWidth)
        XCTAssertLessThan(layout.ticks[1].baseWidth, layout.ticks[2].baseWidth)
        XCTAssertEqual(layout.tickSpacing, MinimapTickLayout.idealSpacing, accuracy: 0.001)
        XCTAssertEqual(layout.maxScrollOffset, 0, accuracy: 0.001)

        // Many turns trigger 320pt height cap, 4pt minimum spacing, and internal rail scroll
        let manyTurns = (0..<120).map { idx in
            AgentTurnRecord(userMessage: "Turn \(idx)", assistantMarkdown: "Reply \(idx)", status: .completed)
        }
        let scrolledLayout = MinimapTickLayout.build(for: manyTurns, viewportHeight: 600)
        XCTAssertEqual(scrolledLayout.ticks.count, 120)
        XCTAssertEqual(scrolledLayout.totalMarkersHeight, MinimapTickLayout.maxRailHeight, accuracy: 0.001)
        XCTAssertEqual(scrolledLayout.tickSpacing, MinimapTickLayout.minSpacing, accuracy: 0.001)
        XCTAssertGreaterThan(scrolledLayout.maxScrollOffset, 100)
        XCTAssertEqual(scrolledLayout.turnIndex(atLocalY: MinimapTickLayout.railVerticalPadding, scrollOffset: 0), 0)
        XCTAssertEqual(scrolledLayout.turnIndex(atLocalY: MinimapTickLayout.railVerticalPadding, scrollOffset: 40), 10)
    }

    func testAlmaTimelineHapticEngineRatchetStylesAndEDCAdaptive() {
        XCTAssertEqual(AlmaTimelineHapticEngine.stepDown(.strong), .medium)
        XCTAssertEqual(AlmaTimelineHapticEngine.stepDown(.medium), .weak)
        XCTAssertEqual(AlmaTimelineHapticEngine.stepDown(.weak), .weak)

        XCTAssertEqual(
            AlmaTimelineHapticEngine.composePattern(style: .single, strength: .strong),
            [.pulse(.strong)]
        )
        XCTAssertEqual(
            AlmaTimelineHapticEngine.composePattern(style: .double, strength: .strong),
            [.pulse(.strong), .delayMs(45), .pulse(.medium)]
        )
        XCTAssertEqual(
            AlmaTimelineHapticEngine.composePattern(style: .engage, strength: .strong),
            [.pulse(.medium), .delayMs(30), .pulse(.strong)]
        )
        XCTAssertEqual(
            AlmaTimelineHapticEngine.composePattern(style: .triple, strength: .strong),
            [.pulse(.medium), .delayMs(35), .pulse(.medium), .delayMs(35), .pulse(.strong)]
        )
        XCTAssertEqual(
            AlmaTimelineHapticEngine.composePattern(style: .soft, strength: .strong),
            [.pulse(.weak)]
        )

        // EDC velocity-adaptive zones
        XCTAssertNil(AlmaTimelineHapticEngine.edcAdaptivePattern(strength: .strong, dtMs: 10, isEndStop: false))
        XCTAssertEqual(
            AlmaTimelineHapticEngine.edcAdaptivePattern(strength: .strong, dtMs: 30, isEndStop: false),
            [.pulse(.medium)]
        )
        XCTAssertEqual(
            AlmaTimelineHapticEngine.edcAdaptivePattern(strength: .strong, dtMs: 80, isEndStop: false),
            [.pulse(.strong)]
        )
        XCTAssertEqual(
            AlmaTimelineHapticEngine.edcAdaptivePattern(strength: .strong, dtMs: 200, isEndStop: false),
            [.pulse(.medium), .delayMs(25), .pulse(.strong)]
        )
        XCTAssertEqual(
            AlmaTimelineHapticEngine.edcAdaptivePattern(strength: .strong, dtMs: 10, isEndStop: true),
            [.pulse(.strong), .delayMs(40), .pulse(.medium)]
        )
    }

    func testTimelineHapticsSettingsPersistence() {
        let suiteName = "TimelineHapticsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = Settings(defaults: defaults)
        XCTAssertTrue(initial.timelineHapticsEnabled)
        XCTAssertEqual(initial.timelineHapticStyle, .edc)
        XCTAssertEqual(initial.timelineHapticStrength, .strong)

        initial.timelineHapticsEnabled = false
        initial.timelineHapticStyle = .engage
        initial.timelineHapticStrength = .medium
        initial.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertFalse(reloaded.timelineHapticsEnabled)
        XCTAssertEqual(reloaded.timelineHapticStyle, .engage)
        XCTAssertEqual(reloaded.timelineHapticStrength, .medium)
    }

    func testTimelineJumpDurationAndEstimatedUnmountedOffsets() {
        let shortDur = TimelineScrollPhysics.timelineJumpDuration(forDistance: 40)
        let kneeDur = TimelineScrollPhysics.timelineJumpDuration(forDistance: TimelineScrollPhysics.shortScrollDistanceKnee)
        let farDur = TimelineScrollPhysics.timelineJumpDuration(forDistance: 12_000)
        XCTAssertGreaterThanOrEqual(shortDur, TimelineScrollPhysics.minShortScrollDuration)
        XCTAssertLessThan(shortDur, kneeDur)
        XCTAssertLessThan(kneeDur, farDur)
        XCTAssertEqual(farDur, 0.52, accuracy: 0.001)

        let turns = (0..<6).map { idx in
            AgentTurnRecord(
                userMessage: "Prompt \(idx)",
                assistantMarkdown: String(repeating: "Line ", count: (idx + 1) * 20),
                status: .completed
            )
        }
        let window = 0..<turns.count
        let mountedOffsets: [UUID: CGFloat] = [
            turns[4].id: 2400,
            turns[5].id: 3200
        ]

        // Index 0 always targets top padding
        XCTAssertEqual(
            AgentTimelineScrollView.estimatedTopOffsetY(
                forTurnIndex: 0,
                windowRange: window,
                turns: turns,
                mountedOffsetsByTurnID: mountedOffsets,
                documentHeight: 4000,
                verticalPadding: 14
            ),
            14,
            accuracy: 0.001
        )

        // Unmounted intermediate turns scale monotonically below earliest mounted anchor (turns[4] @ 2400)
        let est1 = AgentTimelineScrollView.estimatedTopOffsetY(
            forTurnIndex: 1,
            windowRange: window,
            turns: turns,
            mountedOffsetsByTurnID: mountedOffsets,
            documentHeight: 4000
        )
        let est3 = AgentTimelineScrollView.estimatedTopOffsetY(
            forTurnIndex: 3,
            windowRange: window,
            turns: turns,
            mountedOffsetsByTurnID: mountedOffsets,
            documentHeight: 4000
        )
        XCTAssertGreaterThan(est1, 14)
        XCTAssertLessThan(est1, est3)
        XCTAssertLessThan(est3, 2400)
    }

    @MainActor
    func testMinimapUserMarkersExpandSteerMessagesInvalidateCacheAndResolveActiveMarker() {
        let steer1ID = UUID()
        let steer2ID = UUID()
        let steer3ID = UUID()
        let file = TurnChangedFile(path: "Sources/Dif/Demo.swift", statusCode: "M", additions: 5, deletions: 1)

        let turn0 = AgentTurnRecord(
            userMessage: "Initial prompt",
            items: [AgentTurnItem(kind: .markdown(text: "Initial answer"))],
            status: .completed
        )
        var turn1 = AgentTurnRecord(
            userMessage: "Follow up parent",
            items: [
                AgentTurnItem(kind: .markdown(text: "Parent reply")),
                AgentTurnItem(
                    id: steer1ID,
                    kind: .userSteerMessage(text: "Steer one", fullPrompt: nil, attachments: [], timestamp: Date())
                ),
                AgentTurnItem(kind: .markdown(text: "Reply after steer one")),
                AgentTurnItem(
                    id: steer2ID,
                    kind: .userSteerMessage(text: "Steer two", fullPrompt: nil, attachments: [], timestamp: Date())
                ),
                AgentTurnItem(kind: .markdown(text: "Reply after steer two"))
            ],
            status: .running,
            changedFiles: [file]
        )

        let markers1 = MinimapTickLayout.markers(for: [turn0, turn1])
        XCTAssertEqual(markers1.count, 4)
        XCTAssertEqual(markers1[0].id, "turn-\(turn0.id.uuidString)")
        XCTAssertEqual(markers1[1].id, "turn-\(turn1.id.uuidString)")
        XCTAssertEqual(markers1[1].assistantExcerpt, "Parent reply")
        XCTAssertFalse(markers1[1].hasChanges)
        XCTAssertFalse(markers1[1].isActive)
        XCTAssertEqual(markers1[2].id, "steer-\(steer1ID.uuidString)")
        XCTAssertEqual(markers1[2].scrollTargetID, steer1ID)
        XCTAssertEqual(markers1[2].assistantExcerpt, "Reply after steer one")
        XCTAssertEqual(markers1[3].id, "steer-\(steer2ID.uuidString)")
        XCTAssertEqual(markers1[3].scrollTargetID, steer2ID)
        XCTAssertEqual(markers1[3].assistantExcerpt, "Reply after steer two")
        XCTAssertTrue(markers1[3].hasChanges)
        XCTAssertTrue(markers1[3].isActive)

        let layout1 = MinimapTickLayout.build(for: [turn0, turn1], viewportHeight: 700)
        XCTAssertEqual(layout1.ticks.count, 4)
        XCTAssertEqual(layout1.ticks.last?.scrollTargetID, steer2ID)

        // Appending a new steer in the same turn must invalidate LayoutCache
        turn1.items.append(
            AgentTurnItem(
                id: steer3ID,
                kind: .userSteerMessage(text: "Steer three", fullPrompt: nil, attachments: [], timestamp: Date())
            )
        )
        let layout2 = MinimapTickLayout.build(for: [turn0, turn1], viewportHeight: 700)
        XCTAssertNotEqual(layout1, layout2)
        XCTAssertEqual(layout2.ticks.count, 5)
        XCTAssertEqual(layout2.ticks.last?.scrollTargetID, steer3ID)

        // Active marker resolution: near bottom highlights trailing steer, mid-turn resolves steer inside overlapping turn frame
        let markers2 = MinimapTickLayout.markers(for: [turn0, turn1])
        let overlappingFrames: [UUID: CGRect] = [
            turn0.id: CGRect(x: 0, y: -400, width: 600, height: 350),
            turn1.id: CGRect(x: 0, y: -100, width: 600, height: 1200),
            steer1ID: CGRect(x: 0, y: 20, width: 600, height: 60),
            steer2ID: CGRect(x: 0, y: 500, width: 600, height: 60)
        ]
        XCTAssertEqual(
            AgentTimelineScrollView.resolveActiveMarkerIndex(
                markers: markers2,
                frames: overlappingFrames,
                viewportHeight: 700,
                isNearBottom: true
            ),
            4
        )
        XCTAssertEqual(
            AgentTimelineScrollView.resolveActiveMarkerIndex(
                markers: markers2,
                frames: overlappingFrames,
                viewportHeight: 700,
                isNearBottom: false
            ),
            2
        )
    }

    @MainActor
    func testMarkerOffsetEstimationAndProgrammaticJumpProtection() {
        final class FlippedDocView: NSView {
            override var isFlipped: Bool { true }
        }

        let steerID = UUID()
        let turn0 = AgentTurnRecord(
            userMessage: "Prompt 0",
            items: [AgentTurnItem(kind: .markdown(text: "Short answer"))],
            status: .completed
        )
        let turn1 = AgentTurnRecord(
            userMessage: "Prompt 1",
            items: [
                AgentTurnItem(kind: .markdown(text: String(repeating: "Line\n", count: 30) + "```swift\nlet x = 1\n```\n")),
                AgentTurnItem(
                    id: steerID,
                    kind: .userSteerMessage(text: "Steer 1", fullPrompt: nil, attachments: [], timestamp: Date())
                ),
                AgentTurnItem(kind: .markdown(text: "After steer"))
            ],
            status: .completed
        )
        let turn2 = AgentTurnRecord(userMessage: "Prompt 2", assistantMarkdown: "Tail", status: .completed)
        let turns = [turn0, turn1, turn2]
        let markers = MinimapTickLayout.markers(for: turns)
        let steerMarker = markers.first(where: { $0.scrollTargetID == steerID })!

        let mounted: [UUID: CGFloat] = [turn0.id: 14, turn2.id: 2400]
        let measured: [UUID: CGFloat] = [turn0.id: 120, turn1.id: 2248]
        let estTurn1 = AgentTimelineScrollView.estimatedTopOffsetY(
            forTurnIndex: 1,
            windowRange: 0..<3,
            turns: turns,
            mountedOffsetsByTurnID: mounted,
            measuredHeightsByTurnID: measured,
            documentHeight: 3000
        )
        let estSteer = AgentTimelineScrollView.estimatedTopOffsetY(
            forMarker: steerMarker,
            windowRange: 0..<3,
            turns: turns,
            mountedOffsetsByTargetID: mounted,
            measuredHeightsByTurnID: measured,
            documentHeight: 3000
        )
        XCTAssertGreaterThan(estSteer, estTurn1)
        XCTAssertLessThan(estSteer, 2400)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 500))
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 600, height: 6000))
        scrollView.documentView = docView
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let scroller = TimelineDampedScroller()
        scroller.attach(to: scrollView)
        _ = scroller.scrollToTopOffsetY(3600)
        let gen = scroller.beginProgrammaticTimelineJump()
        XCTAssertTrue(scroller.isProgrammaticJumpInFlight)
        XCTAssertTrue(scroller.isProgrammaticTimelineJumpValid(gen))

        XCTAssertTrue(scroller.teleportTopOffsetForTimelineJump(1200, generation: gen))
        XCTAssertEqual(scroller.currentTopOffsetY() ?? -1, 1200, accuracy: 1.0)
        XCTAssertTrue(scroller.isProgrammaticTimelineJumpValid(gen))

        var settled = false
        let started = scroller.scrollToTopOffsetEased(
            800,
            duration: 0.16,
            programmaticGeneration: gen,
            onSettled: { settled = true }
        )
        XCTAssertNotNil(started)
        let deadline = Date(timeIntervalSinceNow: 1.0)
        while !settled && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(scroller.currentTopOffsetY() ?? -1, 800, accuracy: 1.5)
        XCTAssertTrue(scroller.isProgrammaticTimelineJumpValid(gen))

        scroller.finishProgrammaticTimelineJump(generation: gen)
        XCTAssertFalse(scroller.isProgrammaticJumpInFlight)

        let gen2 = scroller.beginProgrammaticTimelineJump()
        scroller.stop()
        XCTAssertFalse(scroller.isProgrammaticTimelineJumpValid(gen2))
        XCTAssertFalse(scroller.isProgrammaticJumpInFlight)
        scroller.detach()
    }

    @MainActor
    func testHapticEngineSoftAlignmentAndPerformerRouting() {
        @MainActor
        final class MockPerformer: TimelineHapticPerforming {
            var levels: [TimelineHapticLevel] = []
            func performHaptic(_ level: TimelineHapticLevel) {
                levels.append(level)
            }
        }

        XCTAssertEqual(AlmaTimelineHapticEngine.level(for: .weak), .weak)
        XCTAssertEqual(AlmaTimelineHapticEngine.level(for: .medium), .medium)
        XCTAssertEqual(AlmaTimelineHapticEngine.level(for: .strong), .strong)
        XCTAssertEqual(
            AlmaTimelineHapticEngine.resolvedLevel(for: .strong, style: .soft),
            .softAlignment
        )
        XCTAssertEqual(
            AlmaTimelineHapticEngine.composePattern(style: .soft, strength: .strong),
            [.pulse(.weak)]
        )

        let previousPerformer = AppEnvironment.hapticPerformer
        let mock = MockPerformer()
        AppEnvironment.hapticPerformer = mock
        defer { AppEnvironment.hapticPerformer = previousPerformer }

        AlmaTimelineHapticEngine.Player.shared.playPreview(style: .single, strength: .strong)
        XCTAssertEqual(mock.levels, [.strong])

        AlmaTimelineHapticEngine.Player.shared.playPreview(style: .soft, strength: .strong)
        XCTAssertEqual(mock.levels, [.strong, .softAlignment])
    }

    @MainActor
    func testEasedScrollMonotonicConvergenceWithoutResetOnDynamicTargetShift() {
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
        let docView = FlippedDocView(frame: NSRect(x: 0, y: 0, width: 600, height: 9000))
        scrollView.documentView = docView
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        let scroller = TimelineDampedScroller()
        scroller.attach(to: scrollView)
        _ = scroller.scrollToTopOffsetY(0)

        // Simulate LazyVStack reflow shifting liveOffsetProvider every tick: must finish monotonically within bounded time.
        var dynamicTarget: CGFloat = 4500
        var settledTop = false
        let gen = scroller.beginProgrammaticTimelineJump()
        let started = scroller.scrollToTopOffsetEased(
            dynamicTarget,
            duration: 0.18,
            programmaticGeneration: gen,
            liveOffsetProvider: {
                dynamicTarget += 35
                return min(dynamicTarget, 5200)
            },
            onSettled: { settledTop = true }
        )
        XCTAssertNotNil(started)
        // Must start smoothly from current position (0), never teleporting
        XCTAssertLessThan(scroller.currentTopOffsetY() ?? 999, 50)

        let topDeadline = Date(timeIntervalSinceNow: 0.6)
        while !settledTop && Date() < topDeadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(settledTop)
        XCTAssertEqual(scroller.currentTopOffsetY() ?? -1, min(dynamicTarget, 5200), accuracy: 40.0)
        scroller.finishProgrammaticTimelineJump(generation: gen)

        // Simulate send-from-top while streaming grows docHeight dynamically: scrollToBottomEased must settle without looping.
        _ = scroller.scrollToTopOffsetY(0)
        var settledBottom = false
        let sendGen = scroller.beginProgrammaticTimelineJump()
        let bottomStarted = scroller.scrollToBottomEased(
            duration: 0.18,
            programmaticGeneration: sendGen,
            onSettled: { settledBottom = true }
        )
        XCTAssertNotNil(bottomStarted)
        let botDeadline = Date(timeIntervalSinceNow: 0.6)
        var grewCount = 0
        while !settledBottom && Date() < botDeadline {
            if grewCount < 6 {
                grewCount += 1
                docView.setFrameSize(NSSize(width: 600, height: docView.frame.height + 60))
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertTrue(settledBottom)
        scroller.finishProgrammaticTimelineJump(generation: sendGen)
        scroller.detach()
        window.close()
    }

    @MainActor
    func testAlmaPathFormatterShortenPathsStripsRepoAndHomePrefixesConsistently() {
        let repoRoot = "/Users/example/work/my-repo"
        let input = """
        Building /Users/example/work/my-repo/Sources/Dif/App.swift:12:4
        Visit https://example.com/Users/example/work/my-repo/ignored
        Check /Users/example/work/my-repo/Tests/DemoTests.swift
        """
        let shortened = AlmaPathFormatter.shortenPaths(in: input, repoRootPath: repoRoot)
        XCTAssertTrue(shortened.contains("Sources/Dif/App.swift:12:4"))
        XCTAssertTrue(shortened.contains("Tests/DemoTests.swift"))
        XCTAssertTrue(shortened.contains("https://example.com/Users/example/work/my-repo/ignored"))
    }

    func testAlmaToolRowPresentationExtractsFirstLineForCommandFallback() {
        let entry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "cmd-1",
            title: "run_command",
            kind: "execute",
            input: "{\"CommandLine\":\"/Users/example/repo/Scripts/build.sh --dev\\necho done\"}",
            output: nil,
            status: .inputAvailable,
            segmentKey: "execute"
        )
        let pres = AlmaToolRowPresentation.build(from: entry, repoRootPath: "/Users/example/repo")
        XCTAssertEqual(pres.object, "Scripts/build.sh --dev …")
        XCTAssertTrue(pres.isRunning)
    }

    func testActiveThreadEffectiveWindowCountExpandsSynchronouslyOnSend() {
        // Short existing thread (3 turns, all visible) appends a 4th turn:
        // window must synchronously expand to 4 so lowerBound stays at 0 (no 1-frame eviction).
        let shortEffective = AgentTimelineScrollView.effectiveWindowCountForActiveThread(
            currentWindowCount: 3,
            observedTurnCount: 3,
            liveTurnCount: 4,
            isFlatAlmaMode: true
        )
        XCTAssertEqual(shortEffective, 4)
        XCTAssertEqual(AgentTimelineScrollView.visibleWindowRange(totalTurns: 4, windowCount: shortEffective), 0..<4)

        // Long existing thread (50 turns, last 10 visible) appends a 51st turn:
        // window expands from 10 to 11 so lowerBound stays pinned at 40.
        let longEffective = AgentTimelineScrollView.effectiveWindowCountForActiveThread(
            currentWindowCount: 10,
            observedTurnCount: 50,
            liveTurnCount: 51,
            isFlatAlmaMode: true
        )
        XCTAssertEqual(longEffective, 11)
        XCTAssertEqual(AgentTimelineScrollView.visibleWindowRange(totalTurns: 51, windowCount: longEffective), 40..<51)

        // Unchanged turn count keeps currentWindowCount as-is.
        XCTAssertEqual(
            AgentTimelineScrollView.effectiveWindowCountForActiveThread(
                currentWindowCount: 10,
                observedTurnCount: 50,
                liveTurnCount: 50,
                isFlatAlmaMode: true
            ),
            10
        )

        // Nil observedTurnCount keeps currentWindowCount without unexpected shift.
        XCTAssertEqual(
            AgentTimelineScrollView.effectiveWindowCountForActiveThread(
                currentWindowCount: 12,
                observedTurnCount: nil,
                liveTurnCount: 50,
                isFlatAlmaMode: true
            ),
            12
        )

        // Empty thread (0 -> 1) initializes safely to 1 without exceeding liveTurnCount.
        XCTAssertEqual(
            AgentTimelineScrollView.effectiveWindowCountForActiveThread(
                currentWindowCount: 0,
                observedTurnCount: 0,
                liveTurnCount: 1,
                isFlatAlmaMode: true
            ),
            1
        )

        // Shrinking turn count (e.g., rollback from 5 -> 3) clamps window count cleanly.
        XCTAssertEqual(
            AgentTimelineScrollView.effectiveWindowCountForActiveThread(
                currentWindowCount: 5,
                observedTurnCount: 5,
                liveTurnCount: 3,
                isFlatAlmaMode: true
            ),
            3
        )
    }

    func testActivityDurationBreakdownUnifiedFormatAndProportions() {
        // Screenshot scenario: 374s thinking + 135s tools = 509s (8m 29s)
        let standard = AlmaActivityDurationBreakdown(thinkingSeconds: 374, toolDurationMs: 135_000)
        XCTAssertNotNil(standard)
        XCTAssertEqual(standard?.thinkingText, "6m 14s")
        XCTAssertEqual(standard?.toolText, "2m 15s")
        XCTAssertEqual(standard?.totalText, "8m 29s")
        XCTAssertEqual(standard?.thinkPercentText, "73%")
        XCTAssertEqual(standard?.toolPercentText, "27%")
        XCTAssertEqual(standard?.hasBoth, true)

        // Extreme ratio scenario: 29s thinking + 24ms tools
        let extreme = AlmaActivityDurationBreakdown(thinkingSeconds: 29, toolDurationMs: 24)
        XCTAssertNotNil(extreme)
        XCTAssertEqual(extreme?.thinkingText, "29s")
        XCTAssertEqual(extreme?.toolText, "24ms")
        XCTAssertEqual(extreme?.totalText, "29s")
        XCTAssertEqual(extreme?.thinkPercentText, ">99%")
        XCTAssertEqual(extreme?.toolPercentText, "<1%")
        XCTAssertEqual(extreme?.thinkBarPercent, 96.0)
        XCTAssertEqual(extreme?.toolBarPercent, 4.0)

        // Single-sided & empty cases
        let onlyThink = AlmaActivityDurationBreakdown(thinkingSeconds: 28, toolDurationMs: 0)
        XCTAssertEqual(onlyThink?.hasThinking, true)
        XCTAssertEqual(onlyThink?.hasTool, false)
        XCTAssertEqual(onlyThink?.thinkPercentText, "100%")

        let onlyTool = AlmaActivityDurationBreakdown(thinkingSeconds: 0, toolDurationMs: 42_000)
        XCTAssertEqual(onlyTool?.hasThinking, false)
        XCTAssertEqual(onlyTool?.hasTool, true)
        XCTAssertEqual(onlyTool?.toolPercentText, "100%")

        XCTAssertNil(AlmaActivityDurationBreakdown(thinkingSeconds: 0, toolDurationMs: 0))

        // Invalid & extreme inputs must never crash or overflow
        XCTAssertNil(AlmaActivityDurationBreakdown(thinkingSeconds: .nan, toolDurationMs: 0))
        XCTAssertNil(AlmaActivityDurationBreakdown(thinkingSeconds: .infinity, toolDurationMs: 0))
        XCTAssertNil(AlmaActivityDurationBreakdown(thinkingSeconds: -.infinity, toolDurationMs: -10))
        XCTAssertNil(AlmaActivityDurationBreakdown(thinkingSeconds: -5, toolDurationMs: -100))

        let nanWithTool = AlmaActivityDurationBreakdown(thinkingSeconds: .nan, toolDurationMs: 500)
        XCTAssertEqual(nanWithTool?.thinkingMs, 0)
        XCTAssertEqual(nanWithTool?.toolMs, 500)
        XCTAssertEqual(nanWithTool?.totalText, "500ms")

        let huge = AlmaActivityDurationBreakdown(
            thinkingSeconds: Double.greatestFiniteMagnitude,
            toolDurationMs: Int.max
        )
        XCTAssertNotNil(huge)
        XCTAssertEqual(huge?.thinkingMs, Int.max / 2)
        XCTAssertEqual(huge?.toolMs, Int.max / 2)
        XCTAssertEqual(huge?.thinkPercentText, "50%")
        XCTAssertEqual(huge?.toolPercentText, "50%")

        // Unified duration formatting boundaries
        XCTAssertEqual(AlmaActivityDurationBreakdown.formatUnifiedDuration(ms: 24), "24ms")
        XCTAssertEqual(AlmaActivityDurationBreakdown.formatUnifiedDuration(ms: 1_000), "1s")
        XCTAssertEqual(AlmaActivityDurationBreakdown.formatUnifiedDuration(ms: 1_200), "1.2s")
        XCTAssertEqual(AlmaActivityDurationBreakdown.formatUnifiedDuration(ms: 9_960), "10s")
        XCTAssertEqual(AlmaActivityDurationBreakdown.formatUnifiedDuration(ms: 59_600), "1m")
        XCTAssertEqual(AlmaActivityDurationBreakdown.formatUnifiedDuration(ms: 120_000), "2m")
        XCTAssertEqual(AlmaActivityDurationBreakdown.formatUnifiedDuration(ms: 3_600_000), "1h")
        XCTAssertEqual(AlmaActivityDurationBreakdown.formatUnifiedDuration(ms: 3_900_000), "1h 5m")
    }

    @MainActor
    func testActivitySummaryIncludesThinkingCountAndRendersCapsuleHTML() {
        let tools = (0..<68).map { idx in
            AlmaTimelineSegment.ToolCallEntry(
                itemID: UUID(),
                callID: "call-\(idx)",
                title: "Read /tmp/repo/Sources/file-\(idx).swift",
                kind: "read",
                input: nil,
                output: "ok",
                status: .outputAvailable,
                durationMs: 100,
                createdAt: Date()
            )
        }

        XCTAssertEqual(
            AlmaActivitySummaryFormatter.summaryText(
                thinkingCount: 5,
                toolEntries: tools,
                permissionCount: 0,
                repoRootPath: nil,
                isChinese: true
            ),
            "5 次思考与 68 个工具"
        )
        XCTAssertEqual(
            AlmaActivitySummaryFormatter.summaryText(
                thinkingCount: 3,
                toolEntries: [],
                permissionCount: 0,
                repoRootPath: nil,
                isChinese: true
            ),
            "3 次思考"
        )
        XCTAssertEqual(
            AlmaActivitySummaryFormatter.summaryText(
                thinkingCount: 5,
                toolEntries: tools,
                permissionCount: 1,
                repoRootPath: nil,
                isChinese: true
            ),
            "5 次思考 · 68 个工具 · 1 项权限"
        )
        XCTAssertEqual(
            AlmaActivitySummaryFormatter.summaryText(
                thinkingCount: 5,
                toolEntries: tools,
                permissionCount: 0,
                repoRootPath: nil,
                isChinese: false
            ),
            "5 thoughts & 68 tools"
        )
        XCTAssertEqual(
            AlmaActivitySummaryFormatter.summaryText(
                thinkingCount: 1,
                toolEntries: Array(tools.prefix(1)),
                permissionCount: 0,
                repoRootPath: nil,
                isChinese: false
            ),
            "1 thought & 1 tool"
        )
        XCTAssertEqual(
            AlmaActivitySummaryFormatter.summaryText(
                thinkingCount: 0,
                toolEntries: Array(tools.prefix(3)),
                permissionCount: 0,
                repoRootPath: nil,
                isChinese: true
            ),
            "用了 3 个工具"
        )
        XCTAssertEqual(
            AlmaActivitySummaryFormatter.summaryText(
                thinkingCount: 0,
                toolEntries: [],
                permissionCount: 2,
                repoRootPath: nil,
                isChinese: false
            ),
            "2 approvals"
        )
        // Single tool without thinking/permissions shortens repo root path
        let singleTool = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-single",
            title: "Inspect /Users/demo/project/Sources/file-0.swift",
            kind: nil,
            input: nil,
            output: "ok",
            status: .outputAvailable,
            durationMs: 100,
            createdAt: Date()
        )
        let singleSummary = AlmaActivitySummaryFormatter.summaryText(
            thinkingCount: 0,
            toolEntries: [singleTool],
            permissionCount: 0,
            repoRootPath: "/Users/demo/project",
            isChinese: true
        )
        XCTAssertEqual(singleSummary, "Inspect Sources/file-0.swift")

        let html = AlmaWebTimelineHTMLBuilder.renderPanelActivityDurationHTML(
            thinkingSeconds: 29,
            toolDurationMs: 24
        )
        XCTAssertTrue(html.contains("tl-p-time-bar"))
        XCTAssertTrue(html.contains("tl-p-time-bar-seg think"))
        XCTAssertTrue(html.contains("tl-p-time-bar-seg tool"))
        XCTAssertTrue(html.contains("tl-p-time-icon think"))
        XCTAssertTrue(html.contains("tl-p-time-icon tool"))
        XCTAssertTrue(html.contains("style=\"flex:96.00 1 0%\""))
        XCTAssertTrue(html.contains("style=\"flex:4.00 1 0%\""))
        XCTAssertFalse(html.contains("style=\"flex:96,"))
        XCTAssertFalse(html.contains("data-tt-has-"))
        XCTAssertTrue(html.contains("data-tt-think-val=\"29s\""))
        XCTAssertTrue(html.contains("data-tt-think-pct=\"&gt;99%\""))
        XCTAssertTrue(html.contains("data-tt-tool-val=\"24ms\""))
        XCTAssertTrue(html.contains("data-tt-tool-pct=\"&lt;1%\""))
        XCTAssertTrue(html.contains("data-tt-total-val=\"29s\""))
        // Total duration sits before the bar group so bars stay right-aligned across rows
        if let durRange = html.range(of: "tl-p-dur-total"),
           let barRange = html.range(of: "tl-p-time-bar-group") {
            XCTAssertLessThan(durRange.lowerBound, barRange.lowerBound)
        } else {
            XCTFail("Expected both total duration and bar group in HTML")
        }

        let onlyThinkHTML = AlmaWebTimelineHTMLBuilder.renderPanelActivityDurationHTML(
            thinkingSeconds: 28,
            toolDurationMs: 0
        )
        XCTAssertTrue(onlyThinkHTML.contains("tl-p-time-icon think"))
        XCTAssertFalse(onlyThinkHTML.contains("tl-p-time-icon tool"))
        XCTAssertTrue(onlyThinkHTML.contains("tl-p-time-icon placeholder"))
        XCTAssertTrue(onlyThinkHTML.contains("style=\"flex:100.00 1 0%\""))
        XCTAssertTrue(onlyThinkHTML.contains("data-tt-think-val=\"28s\""))
        XCTAssertFalse(onlyThinkHTML.contains("data-tt-tool-val"))
        XCTAssertFalse(onlyThinkHTML.contains("data-tt-has-"))

        let fractionalHTML = AlmaWebTimelineHTMLBuilder.renderPanelActivityDurationHTML(
            thinkingSeconds: 374,
            toolDurationMs: 135_000
        )
        XCTAssertTrue(fractionalHTML.contains("style=\"flex:73.48 1 0%\""))
        XCTAssertTrue(fractionalHTML.contains("style=\"flex:26.52 1 0%\""))
        XCTAssertFalse(fractionalHTML.contains(","))
    }
}
