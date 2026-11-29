import Foundation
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
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: waitingTurn), .circleOrbit)

        let thinkingTurn = AgentTurnRecord(
            userMessage: "hi",
            items: [AgentTurnItem(kind: .thinking(text: "analyzing", isStreaming: true, durationSeconds: nil))],
            status: .running
        )
        XCTAssertEqual(AlmaDotIndicatorPhase.resolve(for: thinkingTurn), .particleSphere)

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
}
