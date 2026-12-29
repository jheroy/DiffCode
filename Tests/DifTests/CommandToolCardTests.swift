import Foundation
import XCTest
@testable import DifKit

final class CommandToolCardTests: XCTestCase {
    func testAntigravityCommandToolCallExtractsDescriptionTitleAndConcreteCommand() {
        let startParams: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call-cmd-1"),
                "title": .string("SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk ./Scripts/build-app.sh"),
                "kind": .string("execute"),
                "rawInput": .object([
                    "CommandLine": .string("SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk ./Scripts/build-app.sh"),
                    "WaitMsBeforeAsync": .int(10000),
                    "toolSummary": .string("Build macOS app bundle"),
                ]),
            ]),
        ])

        let started = AntigravityDriver.parseSessionUpdate(startParams)
        XCTAssertEqual(started, [
            .toolCallStarted(
                id: "call-cmd-1",
                title: "Build macOS app bundle",
                kind: "execute",
                input: "SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk ./Scripts/build-app.sh",
                segmentKey: "execute"
            ),
        ])

        // Follow-up tool_call_update repeating raw command as title without rawInput must preserve description title.
        let updateParams: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("call-cmd-1"),
                "title": .string("SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk ./Scripts/build-app.sh"),
                "status": .string("completed"),
                "rawOutput": .string("Build succeeded"),
            ]),
        ])
        let updated = AntigravityDriver.parseSessionUpdate(updateParams)
        guard case .toolCallUpdated(let id, let incomingTitle, let status, let incomingInput, let output)? = updated.first else {
            return XCTFail("Expected .toolCallUpdated, got \(updated)")
        }
        XCTAssertEqual(id, "call-cmd-1")
        XCTAssertEqual(status, .outputAvailable)
        XCTAssertEqual(output, "Build succeeded")

        let merged = CommandToolFormatter.mergeToolCallUpdate(
            previousTitle: "Build macOS app bundle",
            previousKind: "execute",
            previousInput: "SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk ./Scripts/build-app.sh",
            incomingTitle: incomingTitle,
            incomingInput: incomingInput
        )
        XCTAssertEqual(merged.title, "Build macOS app bundle")
        XCTAssertEqual(merged.kind, "execute")
        XCTAssertEqual(merged.input, "SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk ./Scripts/build-app.sh")
    }

    func testCommandToolFallbackTitleWithoutDescriptionAndMultilineCommand() {
        let multiline = "cd Sources/Dif\nswift test --filter CommandToolCardTests"
        let formatted = CommandToolFormatter.format(
            rawTitle: "run_command",
            rawKind: "other",
            rawInput: .object([
                "CommandLine": .string(multiline),
                "WaitMsBeforeAsync": .int(5000),
            ])
        )
        XCTAssertTrue(formatted.isCommandTool)
        XCTAssertEqual(formatted.title, "cd Sources/Dif …")
        XCTAssertEqual(formatted.kind, "execute")
        XCTAssertEqual(formatted.input, multiline)
    }

    func testClaudeCodexOpenCodeAndPersistedCommandFormatting() throws {
        // Claude Bash
        var sawPartialText: [String: Bool] = [:]
        var sawPartialThinking: [String: Bool] = [:]
        var trackedSubagents: [String: SubagentUpdatePayload] = [:]
        let (_, claudeDeltas) = ClaudeDriver.parseStreamFrame(
            .object([
                "type": .string("assistant"),
                "message": .object([
                    "content": .array([
                        .object([
                            "type": .string("tool_use"),
                            "id": .string("cu-bash"),
                            "name": .string("Bash"),
                            "input": .object([
                                "command": .string("git status --short"),
                                "description": .string("Check working tree status"),
                            ]),
                        ]),
                    ]),
                ]),
            ]),
            sawPartialTextByStream: &sawPartialText,
            sawPartialThinkingByStream: &sawPartialThinking,
            trackedSubagentsByID: &trackedSubagents
        )
        XCTAssertEqual(claudeDeltas, [
            .toolCallStarted(
                id: "cu-bash",
                title: "Check working tree status",
                kind: "execute",
                input: "git status --short",
                segmentKey: "execute"
            ),
        ])

        // Codex commandExecution
        let codexDeltas = CodexDriver.parseNotification(
            method: "item/completed",
            params: .object([
                "item": .object([
                    "type": .string("commandExecution"),
                    "id": .string("cx-1"),
                    "command": .string("swift build"),
                    "description": .string("Compile workspace"),
                    "exitCode": .int(0),
                    "aggregatedOutput": .string("Build complete!"),
                ]),
            ])
        )
        XCTAssertEqual(codexDeltas, [
            .toolCallUpdated(
                id: "cx-1",
                title: "Compile workspace",
                status: .outputAvailable,
                input: "swift build",
                output: "Build complete!"
            ),
        ])

        // OpenCode v1 bash tool
        let (_, openCodeDeltas) = OpenCodeDriver.parseSSEEventPayload(
            .object([
                "type": .string("message.part.updated"),
                "data": .object([
                    "sessionID": .string("oc-1"),
                    "part": .object([
                        "type": .string("tool"),
                        "callID": .string("oc-bash"),
                        "tool": .string("bash"),
                        "state": .object([
                            "status": .string("running"),
                            "input": .object([
                                "command": .string("ls -la"),
                                "description": .string("List workspace files"),
                            ]),
                        ]),
                    ]),
                ]),
            ])
        )
        XCTAssertEqual(openCodeDeltas, [
            .toolCallStarted(
                id: "oc-bash",
                title: "List workspace files",
                kind: "execute",
                input: "ls -la",
                segmentKey: "execute"
            ),
        ])

        // Persisted ToolCallEntry with raw JSON input string still formats cleanly in UI
        let entry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "legacy-cmd",
            title: "./Scripts/build-app.sh",
            kind: "execute",
            input: #"{"CommandLine":"./Scripts/build-app.sh","WaitMsBeforeAsync":10000,"toolSummary":"Build release app"}"#,
            output: "line 1\nline 2",
            status: .outputAvailable
        )
        XCTAssertTrue(entry.isCommandTool)
        XCTAssertEqual(entry.displayTitle, "Build release app")
        XCTAssertEqual(entry.displayKind, "execute")
        XCTAssertEqual(entry.displayInput, "./Scripts/build-app.sh")
    }

    func testNonCommandToolsRemainUntouched() {
        let formatted = CommandToolFormatter.format(
            rawTitle: "edit_file",
            rawKind: "edit",
            rawInput: .object([
                "Path": .string("Sources/Dif/App/Settings.swift"),
                "description": .string("Should not hijack edit tool"),
            ])
        )
        XCTAssertFalse(formatted.isCommandTool)
        XCTAssertEqual(formatted.title, "edit_file")
        XCTAssertEqual(formatted.kind, "edit")
    }

    @MainActor
    func testCommandToolOutputDisclosureDefaultsAndSettingsPersistence() {
        let suiteName = "CommandToolCardTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = Settings(defaults: defaults)
        XCTAssertEqual(initial.agentToolDisclosureMode, .collapsed)
        XCTAssertFalse(initial.commandToolOutputDefaultExpanded)

        initial.agentToolDisclosureMode = .minimal
        initial.save()
        let reloadedMinimal = Settings(defaults: defaults)
        XCTAssertEqual(reloadedMinimal.agentToolDisclosureMode, .minimal)
        XCTAssertFalse(reloadedMinimal.commandToolOutputDefaultExpanded)

        initial.commandToolOutputDefaultExpanded = true
        initial.save()

        let reloadedExpanded = Settings(defaults: defaults)
        XCTAssertEqual(reloadedExpanded.agentToolDisclosureMode, .expanded)
        XCTAssertTrue(reloadedExpanded.commandToolOutputDefaultExpanded)

        reloadedExpanded.commandToolOutputDefaultExpanded = false
        reloadedExpanded.save()
        let reloadedCollapsed = Settings(defaults: defaults)
        XCTAssertEqual(reloadedCollapsed.agentToolDisclosureMode, .collapsed)
        XCTAssertFalse(reloadedCollapsed.commandToolOutputDefaultExpanded)

        let completedCommand = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "cmd-done",
            title: "Run tests",
            kind: "execute",
            input: "swift test",
            output: "Test Suite passed",
            status: .outputAvailable
        )
        XCTAssertFalse(completedCommand.initialDetailExpanded(disclosureMode: .minimal))
        XCTAssertFalse(completedCommand.initialOutputExpanded(disclosureMode: .minimal))
        XCTAssertFalse(completedCommand.initialDetailExpanded(defaultCommandOutputExpanded: false))
        XCTAssertFalse(completedCommand.initialOutputExpanded(defaultCommandOutputExpanded: false))
        XCTAssertTrue(completedCommand.initialDetailExpanded(defaultCommandOutputExpanded: true))
        XCTAssertTrue(completedCommand.initialOutputExpanded(defaultCommandOutputExpanded: true))

        let runningCommand = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "cmd-running",
            title: "Build",
            kind: "execute",
            input: "swift build",
            output: "Compiling...",
            status: .inputAvailable
        )
        XCTAssertFalse(runningCommand.initialDetailExpanded(disclosureMode: .minimal))
        XCTAssertFalse(runningCommand.initialOutputExpanded(disclosureMode: .minimal))
        XCTAssertTrue(runningCommand.initialDetailExpanded(defaultCommandOutputExpanded: false))
        XCTAssertFalse(runningCommand.initialOutputExpanded(defaultCommandOutputExpanded: false))
        XCTAssertTrue(runningCommand.initialOutputExpanded(defaultCommandOutputExpanded: true))

        let runningWrite = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "write-running",
            title: "write_file",
            kind: "edit",
            input: #"{"Path":"foo.swift","Content":"let x = 1"}"#,
            output: nil,
            status: .inputAvailable
        )
        XCTAssertTrue(runningWrite.isFileReadWriteTool)
        XCTAssertFalse(runningWrite.initialDetailExpanded(disclosureMode: .minimal))
        XCTAssertFalse(runningWrite.initialDetailExpanded(disclosureMode: .collapsed))
        XCTAssertTrue(runningWrite.initialDetailExpanded(disclosureMode: .expanded))

        let runningSearch = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "search-running",
            title: "grep_search",
            kind: "search",
            input: #"{"query":"AgentToolDisclosureMode"}"#,
            output: nil,
            status: .inputAvailable
        )
        XCTAssertFalse(runningSearch.isFileReadWriteTool)
        XCTAssertFalse(runningSearch.initialDetailExpanded(disclosureMode: .minimal))
        XCTAssertTrue(runningSearch.initialDetailExpanded(disclosureMode: .collapsed))

        let nonCollapsibleEdit = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "edit-1",
            title: "Edit Settings.swift",
            kind: "edit",
            input: nil,
            output: "updated",
            status: .outputAvailable
        )
        XCTAssertFalse(nonCollapsibleEdit.isCommandTool)
        XCTAssertFalse(nonCollapsibleEdit.isReadFileTool)
        XCTAssertFalse(nonCollapsibleEdit.hasCollapsibleOutput)
        XCTAssertFalse(nonCollapsibleEdit.initialDetailExpanded(defaultCommandOutputExpanded: true))
        XCTAssertTrue(nonCollapsibleEdit.initialOutputExpanded(defaultCommandOutputExpanded: false))
    }

    func testLocalAgentAndSubagentTranscriptCommandFormatting() {
        let frame: [String: Any] = [
            "method": "session/update",
            "params": [
                "update": [
                    "sessionUpdate": "tool_call",
                    "toolCallId": "tc-cmd",
                    "kind": "execute",
                    "status": "in_progress",
                    "title": "./Scripts/build-app.sh",
                    "rawInput": [
                        "CommandLine": "./Scripts/build-app.sh",
                        "WaitMsBeforeAsync": 10000,
                        "toolSummary": "Package macOS app",
                    ],
                ],
            ],
        ]
        XCTAssertEqual(
            ACPTransport.extractToolCallEvent(from: frame),
            .toolActivity(
                id: "tc-cmd",
                title: "Package macOS app",
                kind: "execute",
                input: "./Scripts/build-app.sh",
                status: "in_progress",
                output: nil
            )
        )

        let jsonl = """
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command","args":{"CommandLine":"swift build","WaitMsBeforeAsync":5000,"toolSummary":"Build workspace"}}]}
        {"step_index":1,"source":"TOOL","type":"TOOL_RESULT","status":"DONE","content":"Build complete!"}
        """
        let parsed = AntigravitySubagentSupport.parseTranscriptJSONL(
            jsonl,
            childID: "child-1",
            launchPrompt: nil,
            finalize: true
        )
        let toolItem = parsed.items.first {
            if case .toolCall = $0.kind { return true }
            return false
        }
        guard case .toolCall(_, let title, let kind, let input, let output, _, _, _)? = toolItem?.kind else {
            return XCTFail("Expected parsed .toolCall item")
        }
        XCTAssertEqual(title, "Build workspace")
        XCTAssertEqual(kind, "execute")
        XCTAssertEqual(input, "swift build")
        XCTAssertEqual(output, "Build complete!")
    }

    @MainActor
    func testReadFileToolDisplaysFilenameAndLineRangeWithCollapsibleOutputDefault() {
        let antigravityRead = CommandToolFormatter.format(
            rawTitle: "Read /Users/dev/Repo/Sources/Dif/UI/Agent/AgentWorkspaceView.swift",
            rawKind: "read",
            rawInput: .object([
                "Path": .string("/Users/dev/Repo/Sources/Dif/UI/Agent/AgentWorkspaceView.swift"),
                "StartLine": .int(5515),
                "EndLine": .int(5550),
            ])
        )
        XCTAssertTrue(antigravityRead.isReadFileTool)
        XCTAssertFalse(antigravityRead.isCommandTool)
        XCTAssertTrue(antigravityRead.hasCollapsibleOutput)
        XCTAssertEqual(antigravityRead.kind, "read")
        XCTAssertEqual(antigravityRead.title, "AgentWorkspaceView.swift:5515-5550")
        XCTAssertNil(antigravityRead.input)

        let claudeRead = CommandToolFormatter.format(
            rawTitle: "Read",
            rawKind: nil,
            rawInput: .object([
                "file_path": .string("/Users/dev/Repo/Sources/Dif/Core/CommandToolFormatter.swift"),
                "offset": .int(100),
                "limit": .int(25),
            ])
        )
        XCTAssertTrue(claudeRead.isReadFileTool)
        XCTAssertEqual(claudeRead.kind, "read")
        XCTAssertEqual(claudeRead.title, "CommandToolFormatter.swift:100-124")
        XCTAssertNil(claudeRead.input)

        let wholeFileRead = CommandToolFormatter.format(
            rawTitle: "read_file",
            rawKind: "other",
            rawInput: .object([
                "Path": .string("/Users/dev/Repo/Package.swift"),
            ])
        )
        XCTAssertTrue(wholeFileRead.isReadFileTool)
        XCTAssertEqual(wholeFileRead.title, "Package.swift")
        XCTAssertNil(wholeFileRead.input)

        let listDir = CommandToolFormatter.format(
            rawTitle: "list_dir",
            rawKind: "read",
            rawInput: .object([
                "DirectoryPath": .string("/Users/dev/Repo/Sources"),
            ])
        )
        XCTAssertFalse(listDir.isReadFileTool)

        let merged = CommandToolFormatter.mergeToolCallUpdate(
            previousTitle: antigravityRead.title,
            previousKind: antigravityRead.kind,
            previousInput: antigravityRead.input,
            incomingTitle: "Read /Users/dev/Repo/Sources/Dif/UI/Agent/AgentWorkspaceView.swift",
            incomingInput: nil
        )
        XCTAssertEqual(merged.title, "AgentWorkspaceView.swift:5515-5550")
        XCTAssertNil(merged.input)

        let readEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-read-1",
            title: "view_file",
            kind: "read",
            input: #"{"Path":"/Users/dev/Repo/Sources/Dif/App/Settings.swift","StartLine":1,"EndLine":80}"#,
            output: "1: import Foundation\n2: ...",
            status: .outputAvailable
        )
        XCTAssertEqual(readEntry.displayTitle, "Settings.swift:1-80")
        XCTAssertNil(readEntry.displayInput)
        XCTAssertFalse(readEntry.initialDetailExpanded(disclosureMode: .minimal))
        XCTAssertFalse(readEntry.initialDetailExpanded(defaultCommandOutputExpanded: false))
        XCTAssertTrue(readEntry.initialOutputExpanded(defaultCommandOutputExpanded: false))
        XCTAssertTrue(readEntry.initialDetailExpanded(defaultCommandOutputExpanded: true))
        XCTAssertTrue(readEntry.initialOutputExpanded(defaultCommandOutputExpanded: true))
    }

    @MainActor
    func testMinimalModeFoldsCompletedStepsOnceReplyStartsAndTracksToolDuration() {
        let thinkingItem = AgentTurnItem(kind: .thinking(text: "Checking build", isStreaming: false, durationSeconds: 2.0))
        let cmdItem = AgentTurnItem(
            createdAt: Date().addingTimeInterval(-3.5),
            kind: .toolCall(
                id: "cmd-1",
                title: "Build project",
                kind: "execute",
                input: "swift build",
                output: "Done",
                status: .outputAvailable,
                segmentKey: "execute",
                durationMs: nil
            )
        )
        let writeItem = AgentTurnItem(kind: .toolCall(
            id: "write-1",
            title: "write_file",
            kind: "edit",
            input: #"{"Path":"a.swift"}"#,
            output: "ok",
            status: .outputAvailable,
            segmentKey: "edit",
            durationMs: 120
        ))
        let replyItem = AgentTurnItem(kind: .markdown(text: "All done."))

        let preReplyMinimalSegments = AlmaTimelineSegment.group(
            [thinkingItem, cmdItem, writeItem],
            isTurnActive: true,
            toolDisclosureMode: .minimal
        )
        XCTAssertEqual(preReplyMinimalSegments.count, 3)
        for seg in preReplyMinimalSegments {
            if case .item = seg {} else {
                XCTFail("Expected pre-reply steps to remain individual .item segments in minimal mode, got \(seg)")
            }
        }

        let activeReplyMinimalSegments = AlmaTimelineSegment.group(
            [thinkingItem, cmdItem, writeItem, replyItem],
            isTurnActive: true,
            toolDisclosureMode: .minimal
        )
        XCTAssertEqual(activeReplyMinimalSegments.count, 2)
        if case .activityGroup = activeReplyMinimalSegments[0] {} else {
            XCTFail("Expected preceding steps to fold into .activityGroup once reply begins in minimal mode")
        }

        let collapsedSegments = AlmaTimelineSegment.group(
            [thinkingItem, cmdItem, writeItem, replyItem],
            isTurnActive: false,
            toolDisclosureMode: .collapsed
        )
        XCTAssertEqual(collapsedSegments.count, 2)
        if case .activityGroup = collapsedSegments[0] {} else {
            XCTFail("Expected .activityGroup in collapsed mode")
        }

        let finishedMinimalSegments = AlmaTimelineSegment.group(
            [thinkingItem, cmdItem, writeItem, replyItem],
            isTurnActive: false,
            toolDisclosureMode: .minimal
        )
        XCTAssertEqual(finishedMinimalSegments.count, 2)
        if case .activityGroup = finishedMinimalSegments[0] {} else {
            XCTFail("Expected finished steps to fold into .activityGroup in minimal mode")
        }

        var turn = AgentTurnRecord(
            userMessage: "Run build",
            items: [cmdItem]
        )
        AgentWorkspaceActions.applyDelta(
            .toolCallUpdated(id: "cmd-1", title: nil, status: .outputAvailable, input: nil, output: "Done"),
            to: &turn
        )
        guard case .toolCall(_, _, _, _, _, .outputAvailable, _, let computedDurationMs)? = turn.items.first?.kind else {
            return XCTFail("Expected updated .toolCall item")
        }
        XCTAssertNotNil(computedDurationMs)
        XCTAssertGreaterThanOrEqual(computedDurationMs ?? 0, 3000)
    }

    func testAntigravityInitialToolCallHonorsExplicitStatusAndOutput() {
        let completedRead: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call-read-done"),
                "name": .string("read_file"),
                "kind": .string("read"),
                "status": .string("completed"),
                "title": .string("File Sources/Dif/UI/Agent/AlmaMessageViews.swift"),
                "rawInput": .object([
                    "Path": .string("/repo/Sources/Dif/UI/Agent/AlmaMessageViews.swift"),
                    "StartLine": .int(1075),
                    "EndLine": .int(1135),
                ]),
                "rawOutput": .string("Showing lines 1075-1135"),
            ]),
        ])
        let completedDeltas = AntigravityDriver.parseSessionUpdate(completedRead)
        XCTAssertEqual(completedDeltas, [
            .toolCallStarted(
                id: "call-read-done",
                title: "AlmaMessageViews.swift:1075-1135",
                kind: "read",
                input: nil,
                segmentKey: "read"
            ),
            .toolCallUpdated(
                id: "call-read-done",
                title: "AlmaMessageViews.swift:1075-1135",
                status: .outputAvailable,
                input: nil,
                output: "Showing lines 1075-1135"
            ),
        ])

        let inProgressRead: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call-read-run"),
                "name": .string("read_file"),
                "kind": .string("read"),
                "status": .string("in_progress"),
                "rawInput": .object([
                    "Path": .string("/repo/Sources/Dif/UI/Agent/AlmaMessageViews.swift"),
                    "StartLine": .int(1375),
                    "EndLine": .int(1430),
                ]),
            ]),
        ])
        let runningDeltas = AntigravityDriver.parseSessionUpdate(inProgressRead)
        XCTAssertEqual(runningDeltas, [
            .toolCallStarted(
                id: "call-read-run",
                title: "AlmaMessageViews.swift:1375-1430",
                kind: "read",
                input: nil,
                segmentKey: "read"
            ),
            .toolCallUpdated(
                id: "call-read-run",
                title: "AlmaMessageViews.swift:1375-1430",
                status: .inputAvailable,
                input: nil,
                output: nil
            ),
        ])

        let failedRead: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call-read-fail"),
                "name": .string("read_file"),
                "kind": .string("read"),
                "status": .string("failed"),
                "rawOutput": .string("File not found"),
            ]),
        ])
        let failedDeltas = AntigravityDriver.parseSessionUpdate(failedRead)
        XCTAssertEqual(failedDeltas, [
            .toolCallStarted(
                id: "call-read-fail",
                title: "read_file",
                kind: "read",
                input: nil,
                segmentKey: "read"
            ),
            .toolCallUpdated(
                id: "call-read-fail",
                title: "read_file",
                status: .outputError,
                input: nil,
                output: "File not found"
            ),
        ])
    }

    func testAntigravityToolCallTrackerReconcilesUnclosedReadToolsOnNextModelStep() {
        var tracker = AntigravityToolCallTracker()

        XCTAssertEqual(
            tracker.process(.toolCallStarted(id: "r1", title: "AlmaMessageViews.swift:1075-1135", kind: "read", input: nil, segmentKey: "read")),
            [.toolCallStarted(id: "r1", title: "AlmaMessageViews.swift:1075-1135", kind: "read", input: nil, segmentKey: "read")]
        )
        XCTAssertEqual(
            tracker.process(.toolCallStarted(id: "r2", title: "AlmaMessageViews.swift:1375-1430", kind: "read", input: nil, segmentKey: "read")),
            [.toolCallStarted(id: "r2", title: "AlmaMessageViews.swift:1375-1430", kind: "read", input: nil, segmentKey: "read")]
        )
        XCTAssertEqual(
            tracker.process(.toolCallStarted(id: "r3", title: "DoneRead.swift:1-10", kind: "read", input: nil, segmentKey: "read")),
            [.toolCallStarted(id: "r3", title: "DoneRead.swift:1-10", kind: "read", input: nil, segmentKey: "read")]
        )
        XCTAssertEqual(
            tracker.process(.toolCallStarted(id: "cmd-1", title: "Run build", kind: "execute", input: "swift build", segmentKey: "execute")),
            [.toolCallStarted(id: "cmd-1", title: "Run build", kind: "execute", input: "swift build", segmentKey: "execute")]
        )
        XCTAssertEqual(
            tracker.process(.toolCallUpdated(id: "r3", title: nil, status: .outputAvailable, input: nil, output: "ok")),
            [.toolCallUpdated(id: "r3", title: nil, status: .outputAvailable, input: nil, output: "ok")]
        )

        // When next thinking chunk arrives, only unclosed r1 (r2 held in pendingReplyIDs) reconciles; cmd-1 stays untouched.
        let onThinking = tracker.process(.thinkingDelta("Next step..."), pendingReplyIDs: ["r2"])
        XCTAssertEqual(onThinking, [
            .toolCallUpdated(id: "r1", title: "AlmaMessageViews.swift:1075-1135", status: .outputAvailable, input: nil, output: nil),
            .thinkingDelta("Next step..."),
        ])

        // Once r2 is no longer awaiting permission, messageDelta reconciles it in order and drains tracker.
        let onMessage = tracker.process(.messageDelta("All checked."), pendingReplyIDs: [])
        XCTAssertEqual(onMessage, [
            .toolCallUpdated(id: "r2", title: "AlmaMessageViews.swift:1375-1430", status: .outputAvailable, input: nil, output: nil),
            .messageDelta("All checked."),
        ])
        XCTAssertTrue(tracker.drainReconcilableCompletions().isEmpty)
    }

    func testMergeToolCallUpdateKeepsValidJSONAndCacheSkipsOversizedAndNonFormattedTools() throws {
        // 1. Merging location paths into incoming JSON preserves valid JSON structure across updates
        let merged1 = CommandToolFormatter.mergeToolCallUpdate(
            previousTitle: "edit_file",
            previousKind: "edit",
            previousInput: "{\"old\":1}\n/repo/Sources/Foo.swift",
            incomingTitle: "edit_file",
            incomingInput: "{\"new\":2}"
        )
        let json1 = try XCTUnwrap(merged1.input)
        let obj1 = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json1.utf8)) as? [String: Any])
        XCTAssertEqual(obj1["new"] as? Int, 2)
        XCTAssertEqual(obj1["paths"] as? [String], ["/repo/Sources/Foo.swift"])

        let merged2 = CommandToolFormatter.mergeToolCallUpdate(
            previousTitle: "edit_file",
            previousKind: "edit",
            previousInput: json1,
            incomingTitle: "edit_file",
            incomingInput: "{\"step\":3}"
        )
        let json2 = try XCTUnwrap(merged2.input)
        let obj2 = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json2.utf8)) as? [String: Any])
        XCTAssertEqual(obj2["step"] as? Int, 3)
        XCTAssertEqual(obj2["paths"] as? [String], ["/repo/Sources/Foo.swift"])

        // 2. StringFormatCache only caches command/read tools and skips >8KB inputs
        CommandToolFormatter.clearFormatCacheForTesting()
        _ = CommandToolFormatter.format(rawTitle: "edit_file", rawKind: "edit", inputText: #"{"Path":"a.swift"}"#)
        XCTAssertEqual(CommandToolFormatter.formatCacheCount, 0)

        let hugeCommand = String(repeating: "a", count: 9_000)
        _ = CommandToolFormatter.format(rawTitle: "run_command", rawKind: "execute", inputText: hugeCommand)
        XCTAssertEqual(CommandToolFormatter.formatCacheCount, 0)

        _ = CommandToolFormatter.format(rawTitle: "run_command", rawKind: "execute", inputText: "git status")
        XCTAssertEqual(CommandToolFormatter.formatCacheCount, 1)
    }

    @MainActor
    func testSkillFileReadsDisplaySkillDirectoryNameAndRecoverFromLegacyFrontmatter() {
        let inputSkill = CommandToolFormatter.format(
            rawTitle: "read_file",
            rawKind: "read",
            rawInput: .object([
                "Path": .string("/Users/dev/.config/skills/ponytail/SKILL.md"),
                "StartLine": .int(1),
                "EndLine": .int(40),
            ])
        )
        XCTAssertTrue(inputSkill.isReadFileTool)
        XCTAssertEqual(inputSkill.title, "ponytail/SKILL.md:1-40")

        let titlePathSkill = CommandToolFormatter.format(
            rawTitle: "Read /Users/dev/.agents/skills/run-workflow/skill.md",
            rawKind: nil,
            rawInput: nil
        )
        XCTAssertTrue(titlePathSkill.isReadFileTool)
        XCTAssertEqual(titlePathSkill.title, "run-workflow/skill.md")

        let builtinSkill = CommandToolFormatter.format(
            rawTitle: "Read",
            rawKind: "read",
            rawInput: .object(["uri": .string("builtin://plan-mode/SKILL.md")])
        )
        XCTAssertEqual(builtinSkill.title, "plan-mode/SKILL.md")

        let rootBareSkill = CommandToolFormatter.format(
            rawTitle: "read_file",
            rawKind: "read",
            rawInput: .object(["Path": .string("/SKILL.md")])
        )
        XCTAssertEqual(rootBareSkill.title, "SKILL.md")

        // Antigravity ACP locations fallback when title is generic or bare SKILL.md
        let acpParams: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("call-skill-loc"),
                "title": .string("Read SKILL.md"),
                "kind": .string("read"),
                "locations": .array([
                    .object(["path": .string("/Users/dev/builtin/skills/agy-customizations/SKILL.md")]),
                ]),
            ]),
        ])
        let acpEvents = AntigravityDriver.parseSessionUpdate(acpParams)
        XCTAssertEqual(acpEvents.first, .toolCallStarted(
            id: "call-skill-loc",
            title: "agy-customizations/SKILL.md",
            kind: "read",
            input: nil,
            segmentKey: "read"
        ))

        // Idempotent re-formatting inside ToolCallEntry & AlmaToolRowPresentation
        let entry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-skill-1",
            title: inputSkill.title,
            kind: inputSkill.kind,
            input: nil,
            output: "---\nname: ponytail\n---\nBody",
            status: .outputAvailable
        )
        XCTAssertEqual(entry.displayTitle, "ponytail/SKILL.md:1-40")
        let pres = AlmaToolRowPresentation.build(from: entry, repoRootPath: nil)
        XCTAssertEqual(pres.object, "ponytail/SKILL.md:1-40")

        // Legacy persisted entry with bare SKILL.md recovers skill name from frontmatter output
        let legacyEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-skill-legacy",
            title: "SKILL.md",
            kind: "read",
            input: nil,
            output: "Showing lines 1-30 of 80\n1: ---\n2: name: ponytail-audit\n3: description: Audit\n4: ---\n5: Body",
            status: .outputAvailable
        )
        let legacyPres = AlmaToolRowPresentation.build(from: legacyEntry, repoRootPath: nil)
        XCTAssertEqual(legacyPres.object, "ponytail-audit/SKILL.md")
    }

    @MainActor
    func testNonZeroCommandExitCodePromotesStatusToOutputError() {
        let nonZeroJSON = #"{"exit_code":2,"output":"Command exited with code 2.\n\nCommand output:\nls: cannot access '/missing': No such file or directory\r\n"}"#
        let zeroJSONWithExitMention = #"{"exit_code":0,"output":"grep matched \"exit_code\":2 in file"}"#
        let truncatedNonZeroJSON = #"{"exit_code":2,"output":"Command exited with code 2…"#
        let truncatedZeroJSON = #"{"exit_code":0,"output":"\"exit_code\":2…"#

        XCTAssertEqual(
            CommandToolFormatter.resolvedToolStatus(.outputAvailable, output: nonZeroJSON, isCommandTool: true),
            .outputError
        )
        XCTAssertEqual(
            CommandToolFormatter.resolvedToolStatus(.outputAvailable, output: zeroJSONWithExitMention, isCommandTool: true),
            .outputAvailable
        )
        XCTAssertEqual(
            CommandToolFormatter.resolvedToolStatus(.outputAvailable, output: truncatedNonZeroJSON, isCommandTool: true),
            .outputError
        )
        XCTAssertEqual(
            CommandToolFormatter.resolvedToolStatus(.outputAvailable, output: truncatedZeroJSON, isCommandTool: true),
            .outputAvailable
        )
        XCTAssertEqual(
            CommandToolFormatter.resolvedToolStatus(
                .outputAvailable,
                output: "Command exited with code 2.\nNo such file or directory",
                isCommandTool: true
            ),
            .outputError
        )
        XCTAssertEqual(
            CommandToolFormatter.resolvedToolStatus(
                .outputAvailable,
                output: nonZeroJSON,
                isCommandTool: false,
                isReadFileTool: true
            ),
            .outputAvailable
        )

        // ACP `tool_call_update` reporting status="completed" with rawOutput exit_code=2 maps to .outputError
        let acpFailedCmd: JSONValue = .object([
            "update": .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("call-cmd-fail"),
                "title": .string("执行中间的必错命令"),
                "kind": .string("execute"),
                "status": .string("completed"),
                "rawOutput": .object([
                    "exit_code": .int(2),
                    "output": .string("Command exited with code 2.\n\nCommand output:\nls: cannot access '/missing': No such file or directory\r\n"),
                ]),
            ]),
        ])
        let acpEvents = AntigravityDriver.parseSessionUpdate(acpFailedCmd)
        XCTAssertEqual(acpEvents.count, 1)
        if case .toolCallUpdated(let id, _, let status, _, _) = acpEvents[0] {
            XCTAssertEqual(id, "call-cmd-fail")
            XCTAssertEqual(status, .outputError)
        } else {
            XCTFail("Expected .toolCallUpdated")
        }

        // Persisted/replayed ToolCallEntry also normalizes .outputAvailable + exit_code:2 to .outputError
        let persistedEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-persisted-fail",
            title: "执行中间的必错命令",
            kind: "execute",
            input: "ls /path_that_definitely_does_not_exist_test_error",
            output: nonZeroJSON,
            status: .outputAvailable
        )
        XCTAssertEqual(persistedEntry.status, .outputError)
    }

    @MainActor
    func testFormatToolOutputUnwrapsCommandJSONAndNormalizesNewlines() {
        let rawEnvelope = #"{"exit_code":0,"output":"Duration: 33s\nCommand exited with code 0.\n\nCommand output:\n[0/3] Write swift-version.txt\r\n[0/1] Planning build\r\n"}"#
        let formatted = CommandToolFormatter.formatToolOutput(rawEnvelope, isCommandTool: true)
        XCTAssertEqual(
            formatted,
            "[0/3] Write swift-version.txt\n[0/1] Planning build"
        )
        XCTAssertNil(CommandToolFormatter.extractNonZeroExitCode(from: rawEnvelope, isCommandTool: true))

        let entry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-fmt-1",
            title: "swift build",
            kind: "execute",
            input: "swift build",
            output: rawEnvelope,
            status: .outputAvailable
        )
        XCTAssertEqual(entry.displayOutput, formatted)
        XCTAssertNil(entry.nonZeroExitCode)

        let stdErrJSON = #"{"exit_code":2,"stdout":"step 1\r\n","stderr":"boom\r\n"}"#
        let stdErrFormatted = CommandToolFormatter.formatToolOutput(stdErrJSON, isCommandTool: true)
        XCTAssertEqual(stdErrFormatted, "step 1\n\n[stderr]\nboom")
        XCTAssertEqual(CommandToolFormatter.extractNonZeroExitCode(from: stdErrJSON, isCommandTool: true), 2)

        let metadataOnlyJSON = #"{"exit_code":0,"output":"Duration: 1s\nCommand exited with code 0.\n"}"#
        XCTAssertNil(CommandToolFormatter.formatToolOutput(metadataOnlyJSON, isCommandTool: true))

        let truncatedJSON = #"{"exit_code":0,"output":"Duration: 5s\nCommand output:\nline1\r\nline2"# + "\n… [truncated 120 chars]"
        let truncatedFormatted = CommandToolFormatter.formatToolOutput(truncatedJSON, isCommandTool: true)
        XCTAssertEqual(
            truncatedFormatted,
            "line1\nline2\n… [truncated 120 chars]"
        )

        let readFileJSON = #"{"exit_code":0,"output":"literal file content"}"#
        XCTAssertEqual(
            CommandToolFormatter.formatToolOutput(readFileJSON, isCommandTool: false, isReadFileTool: true),
            readFileJSON
        )
    }

    func testPiAndOpenCodeReadWriteEditAndCacheUsageFormatting() {
        // 1. Pi read start -> end with bare "read" title must preserve filename & line range and unwrap result text.
        let piReadStart = PiRPCDriver.parseEventDeltas(.object([
            "type": .string("tool_execution_start"),
            "toolCallId": .string("pi-r1"),
            "toolName": .string("read"),
            "args": .object([
                "path": .string("/Users/dev/Repo/Sources/Dif/Core/CommandToolFormatter.swift"),
                "offset": .int(100),
                "limit": .int(50),
            ]),
        ]))
        XCTAssertEqual(piReadStart, [
            .toolCallStarted(
                id: "pi-r1",
                title: "CommandToolFormatter.swift:100-149",
                kind: "read",
                input: nil,
                segmentKey: "read"
            ),
        ])

        let piReadEnd = PiRPCDriver.parseEventDeltas(
            .object([
                "type": .string("tool_execution_end"),
                "toolCallId": .string("pi-r1"),
                "toolName": .string("read"),
                "isError": .bool(false),
                "result": .object([
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("line 100\nline 101")]),
                    ]),
                ]),
            ]),
            knownToolNamesByID: ["pi-r1": "read"],
            knownToolArgsByID: [
                "pi-r1": .object([
                    "path": .string("/Users/dev/Repo/Sources/Dif/Core/CommandToolFormatter.swift"),
                    "offset": .int(100),
                    "limit": .int(50),
                ]),
            ]
        )
        XCTAssertEqual(piReadEnd, [
            .toolCallUpdated(
                id: "pi-r1",
                title: "CommandToolFormatter.swift:100-149",
                status: .outputAvailable,
                input: nil,
                output: "line 100\nline 101"
            ),
        ])

        // Even without knownToolArgsByID, mergeToolCallUpdate must not overwrite "Package.swift" with bare "read".
        let preservedWholeRead = CommandToolFormatter.mergeToolCallUpdate(
            previousTitle: "Package.swift",
            previousKind: "read",
            previousInput: nil,
            incomingTitle: "read",
            incomingInput: nil
        )
        XCTAssertEqual(preservedWholeRead.title, "Package.swift")
        XCTAssertEqual(preservedWholeRead.kind, "read")

        // 2. Pi write & edit include filename and line numbers.
        let piWriteStart = PiRPCDriver.parseEventDeltas(.object([
            "type": .string("tool_execution_start"),
            "toolCallId": .string("pi-w1"),
            "toolName": .string("write"),
            "args": .object([
                "path": .string("/Users/dev/Repo/Sources/Foo.swift"),
                "content": .string("import Foundation\nlet a = 1\nlet b = 2\n"),
            ]),
        ]))
        XCTAssertEqual(piWriteStart.first, .toolCallStarted(
            id: "pi-w1",
            title: "Foo.swift:1-3",
            kind: "write",
            input: #"{"content":"import Foundation\nlet a = 1\nlet b = 2\n","path":"/Users/dev/Repo/Sources/Foo.swift"}"#,
            segmentKey: "write"
        ))

        let piEditEnd = PiRPCDriver.parseEventDeltas(
            .object([
                "type": .string("tool_execution_end"),
                "toolCallId": .string("pi-e1"),
                "toolName": .string("edit"),
                "isError": .bool(false),
                "result": .object([
                    "content": .array([
                        .object(["type": .string("text"), "text": .string("Successfully replaced 1 block(s)")]),
                    ]),
                    "details": .object([
                        "firstChangedLine": .int(42),
                        "diff": .string("-42 let old = 1\n+42 let new = 2\n+43 let extra = 3"),
                    ]),
                ]),
            ]),
            knownToolNamesByID: ["pi-e1": "edit"],
            knownToolArgsByID: [
                "pi-e1": .object(["path": .string("/Users/dev/Repo/Sources/Bar.swift")]),
            ]
        )
        XCTAssertEqual(piEditEnd, [
            .toolCallUpdated(
                id: "pi-e1",
                title: "Bar.swift:42-43",
                status: .outputAvailable,
                input: nil,
                output: "Successfully replaced 1 block(s)"
            ),
        ])

        // 3. OpenCode v2 session.tool.input.started -> session.tool.called (omits name) -> session.tool.success
        var trackedNames: [String: String] = ["oc-r1": "read", "oc-w1": "write"]
        let ocReadStart = OpenCodeDriver.parseSSEEventPayload(.object([
            "type": .string("session.tool.input.started"),
            "data": .object([
                "sessionID": .string("ses-1"),
                "id": .string("oc-r1"),
                "name": .string("read"),
            ]),
        ]))
        XCTAssertEqual(ocReadStart.deltas, [
            .toolCallStarted(id: "oc-r1", title: "read", kind: "read", input: nil, segmentKey: "read"),
        ])

        let ocReadCalled = OpenCodeDriver.parseSSEEventPayload(
            .object([
                "type": .string("session.tool.called"),
                "data": .object([
                    "sessionID": .string("ses-1"),
                    "id": .string("oc-r1"),
                    "input": .object([
                        "path": .string("/Users/dev/Repo/Scripts/build-app.sh"),
                    ]),
                ]),
            ]),
            knownToolNamesByID: trackedNames
        )
        XCTAssertEqual(ocReadCalled.deltas, [
            .toolCallUpdated(id: "oc-r1", title: "build-app.sh", status: .inputAvailable, input: nil, output: nil),
        ])

        let ocReadSuccess = OpenCodeDriver.parseSSEEventPayload(
            .object([
                "type": .string("session.tool.success"),
                "data": .object([
                    "sessionID": .string("ses-1"),
                    "id": .string("oc-r1"),
                    "content": .array([
                        .object([
                            "type": .string("text"),
                            "text": .string("Read file /Users/dev/Repo/Scripts/build-app.sh, lines 1-373\n1: #!/bin/bash"),
                        ]),
                    ]),
                ]),
            ]),
            knownToolNamesByID: trackedNames,
            knownToolInputsByID: ["oc-r1": .object(["path": .string("/Users/dev/Repo/Scripts/build-app.sh")])]
        )
        XCTAssertEqual(ocReadSuccess.deltas, [
            .toolCallUpdated(
                id: "oc-r1",
                title: "build-app.sh:1-373",
                status: .outputAvailable,
                input: nil,
                output: "Read file /Users/dev/Repo/Scripts/build-app.sh, lines 1-373\n1: #!/bin/bash"
            ),
        ])

        trackedNames["oc-w1"] = "write"
        let ocWriteCalled = OpenCodeDriver.parseSSEEventPayload(
            .object([
                "type": .string("session.tool.called"),
                "data": .object([
                    "sessionID": .string("ses-1"),
                    "id": .string("oc-w1"),
                    "input": .object([
                        "filePath": .string("/Users/dev/Repo/Sources/App.swift"),
                        "content": .string("line1\nline2"),
                    ]),
                ]),
            ]),
            knownToolNamesByID: trackedNames
        )
        XCTAssertEqual(ocWriteCalled.deltas, [
            .toolCallUpdated(
                id: "oc-w1",
                title: "App.swift:1-2",
                status: .inputAvailable,
                input: #"{"content":"line1\nline2","filePath":"/Users/dev/Repo/Sources/App.swift"}"#,
                output: nil
            ),
        ])
    }
}
