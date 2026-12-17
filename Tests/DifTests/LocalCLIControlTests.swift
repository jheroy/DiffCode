import XCTest
@testable import DifKit

final class LocalCLIControlTests: XCTestCase {

    // MARK: - 1. RuntimeMode Privilege Ordering

    func testRuntimeModePrivilegeOrderingAndClamping() {
        let ordered: [RuntimeMode] = [.disabled, .readOnly, .approvalRequired, .autoAcceptEdits, .fullAccess]
        for i in 0..<ordered.count {
            for j in 0..<ordered.count {
                XCTAssertEqual(ordered[i].exceeds(ordered[j]), i > j)
                XCTAssertEqual(ordered[i].clamped(toMax: ordered[j]), i <= j ? ordered[i] : ordered[j])
            }
        }
        let cliOrdered: [CLIControlMode] = [.off, .readOnly, .enabled]
        for i in 0..<cliOrdered.count {
            for j in 0..<cliOrdered.count {
                XCTAssertEqual(cliOrdered[i].exceeds(cliOrdered[j]), i > j)
                XCTAssertEqual(cliOrdered[i].clamped(toMax: cliOrdered[j]), i <= j ? cliOrdered[i] : cliOrdered[j])
            }
        }
    }

    // MARK: - 2. Thread Lineage Persistence

    func testSpawnedByThreadIDPersistenceAndBackwardCompatibility() throws {
        let parentID = UUID()
        let child = AgentThreadRecord(
            title: "Child Session",
            origin: .chat,
            runtimeMode: .readOnly,
            cliControlMode: .readOnly,
            spawnedByThreadID: parentID
        )
        XCTAssertTrue(child.isAgentChildSession)
        XCTAssertFalse(child.isChildThread) // Not a native provider .subagent
        XCTAssertTrue(child.isNestedChildThread) // Nested under parent top strip, hidden from top-level sidebar

        let data = try SharedJSONCodecs.iso8601SortedEncoder.encode(child)
        let decoded = try SharedJSONCodecs.iso8601Decoder.decode(AgentThreadRecord.self, from: data)
        XCTAssertEqual(decoded.spawnedByThreadID, parentID)
        XCTAssertEqual(decoded.cliControlMode, .readOnly)
        XCTAssertTrue(decoded.isAgentChildSession)
        XCTAssertTrue(decoded.isNestedChildThread)

        // Legacy JSON without `spawnedByThreadID` or `cliControlMode` still decodes cleanly.
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        dict.removeValue(forKey: "spawnedByThreadID")
        dict.removeValue(forKey: "cliControlMode")
        let legacyData = try JSONSerialization.data(withJSONObject: dict)
        let legacyDecoded = try SharedJSONCodecs.iso8601Decoder.decode(AgentThreadRecord.self, from: legacyData)
        XCTAssertNil(legacyDecoded.spawnedByThreadID)
        XCTAssertEqual(legacyDecoded.cliControlMode, .off)
        XCTAssertFalse(legacyDecoded.isAgentChildSession)
        XCTAssertFalse(legacyDecoded.isNestedChildThread)

        // ThreadIndexEntry preserves spawnedByThreadID & cliControlMode across index hydration.
        let entry = ThreadIndexEntry(record: child)
        XCTAssertEqual(entry.spawnedByThreadID, parentID)
        XCTAssertEqual(entry.cliControlMode, .readOnly)
        let stub = AgentThreadRecord(indexEntry: entry)
        XCTAssertEqual(stub.spawnedByThreadID, parentID)
        XCTAssertEqual(stub.cliControlMode, .readOnly)
        XCTAssertTrue(stub.isAgentChildSession)
        XCTAssertTrue(stub.isNestedChildThread)
    }

    // MARK: - 3. Right-Click Copy Session Format & Prompt Hints

    func testCopiedSessionClipboardPayloadIdentifiesDiffCodeAndRoundTrips() throws {
        let threadID = UUID()
        let ref = SessionReference(
            id: threadID,
            title: "Investigate Auth Bug",
            repoRootPath: "/tmp/demo-repo",
            provider: "claude",
            modelID: "claude-sonnet-4-5"
        )

        let clipboardJSON = SessionReferenceCodec.clipboardJSONString(for: ref)
        XCTAssertTrue(clipboardJSON.contains("\"source\" : \"DiffCode\"") || clipboardJSON.contains("\"source\":\"DiffCode\""))
        XCTAssertTrue(clipboardJSON.contains("diffcode_session"))
        XCTAssertTrue(clipboardJSON.contains("dif session show \(threadID.uuidString)"))
        XCTAssertTrue(clipboardJSON.contains("dif session messages \(threadID.uuidString)"))
        XCTAssertTrue(clipboardJSON.contains("dif session send \(threadID.uuidString)"))

        // Must still round-trip cleanly back into SessionReference when pasted into DiffCode composer.
        let decoded = try XCTUnwrap(SessionReferenceCodec.decodeClipboardPayload(clipboardJSON))
        XCTAssertEqual(decoded, ref)

        // Agent prompt context must retain `[Referenced Sessions Metadata]` and include CLI usage hints.
        let context = SessionReferenceCodec.agentPromptContext(for: [ref])
        XCTAssertTrue(context.contains("[Referenced Sessions Metadata]"))
        XCTAssertTrue(context.contains("DiffCode desktop sessions"))
        XCTAssertTrue(context.contains("dif session show"))
        XCTAssertTrue(context.contains("dif session messages"))
        XCTAssertTrue(context.contains("dif session output"))
        XCTAssertTrue(context.contains("dif session send"))
        XCTAssertTrue(context.contains("dif session wait"))

        // Review report context preserves existing test contract wording.
        let reviewRef = SessionReference.reviewReport(
            id: UUID(),
            title: "Auth Review",
            reportFilePath: "/tmp/auth-review.md"
        )
        let reviewCtx = SessionReferenceCodec.agentPromptContext(for: [reviewRef])
        XCTAssertTrue(reviewCtx.contains("Read the Markdown report at `reportFilePath`"))

        // Reject non-DiffCode third-party JSON even when id/title/source/type overlap with allowed key names.
        let foreignTicket = "{\"id\":\"\(threadID.uuidString)\",\"title\":\"Bug\",\"source\":\"Jira\",\"type\":\"ticket\"}"
        XCTAssertNil(SessionReferenceCodec.decodeClipboardPayload(foreignTicket))
    }

    // MARK: - 4. Read-Only Shell Allowlist for `dif`

    func testReadOnlyShellAllowlistAllowsReadOnlyDifAndBlocksMutatingDif() {
        let repoRoot = URL(fileURLWithPath: "/tmp/demo-repo", isDirectory: true)
        let allowedCommands = [
            "dif --help",
            "dif status --json",
            "dif --json status",
            "dif capabilities --provider claude",
            "dif caps",
            "dif providers",
            "dif models --query sonnet",
            "dif projects",
            "dif project ls",
            "dif project show current",
            "dif sessions --status running --json",
            "dif session ls",
            "dif session show current",
            "dif session get current",
            "dif session messages 12345678-1234-1234-1234-123456789abc --full",
            "dif session output current",
            "dif session last current",
            "dif session diff current",
            "dif session search auth",
            "dif session children current",
            "dif session wait 12345678-1234-1234-1234-123456789abc --timeout 60",
            "dif threads --limit 10",
            "dif thread output current",
            "dif vcs status --project current",
            "dif vcs refs --project current",
            "dif vcs branches --project current",
        ]
        for cmd in allowedCommands {
            XCTAssertTrue(
                ACPTransport.isReadOnlyShellCommand(cmd, repoRoot: repoRoot),
                "Expected read-only dif command to be allowed: \(cmd)"
            )
        }

        let blockedCommands = [
            "dif",
            "dif /tmp/demo-repo",
            "dif open /tmp/demo-repo",
            "dif session status current",
            "dif session send current hello",
            "dif session spawn --title test hello",
            "dif session create --title test",
            "dif session cancel 12345678-1234-1234-1234-123456789abc",
            "dif session stop 12345678-1234-1234-1234-123456789abc",
            "dif session delete 12345678-1234-1234-1234-123456789abc",
            "dif session rename current hacked",
            "dif session runtime-mode current fullAccess",
            "dif status --token secret",
            "dif status --as-thread 12345678-1234-1234-1234-123456789abc",
            "DIF_CONTROL_TOKEN=foo dif status",
            "printf '--token x' | xargs dif status",
            "dif vcs status --cwd /etc",
            "C=--cwd; dif vcs status $C /etc",
            "X=../../../etc; dif vcs status --cwd ./$X",
        ]
        for cmd in blockedCommands {
            XCTAssertFalse(
                ACPTransport.isReadOnlyShellCommand(cmd, repoRoot: repoRoot),
                "Expected mutating/unsafe dif command to be blocked in read-only mode: \(cmd)"
            )
        }
        // 4a. Generic repo path check still permits legitimate filenames containing `$` (e.g., Remix `$id.tsx`, Java `Foo$Bar.class`).
        XCTAssertTrue(ACPTransport.isPathWithinRepo("src/routes/$id.tsx", repoRoot: repoRoot))
        XCTAssertTrue(ACPTransport.isPathWithinRepo("build/Foo$Bar.class", repoRoot: repoRoot))

        // 4b. Plan mode & cliControlMode == .readOnly CLI reminders switch to read-only wording even when runtimeMode is fullAccess.
        let planReminder = SkillRegistry.diffCodeCLIReminderPreamble(
            threadID: UUID(),
            isChildSession: false,
            runtimeMode: .fullAccess,
            interactionMode: .plan,
            cliControlMode: .enabled
        )
        XCTAssertTrue(planReminder.contains("Read-Only"))
        XCTAssertTrue(planReminder.contains("`plan` mode"))

        let cliROReminder = SkillRegistry.diffCodeCLIReminderPreamble(
            threadID: UUID(),
            isChildSession: false,
            runtimeMode: .fullAccess,
            interactionMode: .default,
            cliControlMode: .readOnly
        )
        XCTAssertTrue(cliROReminder.contains("Read-Only"))
        XCTAssertTrue(cliROReminder.contains("read-only"))
    }

    private func makeTestHarness() async throws -> (LocalCLIControlServer, OrchestrationEngine, URL) {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-cli-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let store = ThreadStore(directoryURL: tmpDir.appendingPathComponent("threads", isDirectory: true))
        let engine = OrchestrationEngine(threadStore: store)
        let projectID = UUID()
        let bridge = LocalCLIControlBridge(
            orchestration: engine,
            serverVersion: "1.0.0-test",
            listProjects: {
                [
                    ConnectProjectSummary(
                        id: projectID.uuidString,
                        title: "DemoProject",
                        workspaceRoot: tmpDir.path
                    )
                ]
            },
            listProviders: {
                [
                    ProviderHealthStatus(provider: .agy, isInstalled: true, isAuthenticated: true, transportKind: .acp),
                    ProviderHealthStatus(provider: .claude, isInstalled: true, isAuthenticated: true, transportKind: .cliStreamJson),
                    ProviderHealthStatus(provider: .codex, isInstalled: true, isAuthenticated: true, transportKind: .jsonRpcStdio),
                ]
            },
            listProviderConfigs: {
                [
                    ProviderInstanceConfig(id: "agy", kind: .agy, label: "Antigravity"),
                    ProviderInstanceConfig(id: "claude", kind: .claude, label: "Claude Code"),
                    ProviderInstanceConfig(id: "codex", kind: .codex, label: "Codex"),
                ]
            },
            listModels: { provider, _ in
                let all = [
                    ProviderModelDescriptor(id: "gemini-2.5-pro", name: "Gemini 2.5 Pro", provider: .agy, isDefault: true),
                    ProviderModelDescriptor(id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5", provider: .claude, isDefault: true),
                    ProviderModelDescriptor(id: "gpt-5-codex", name: "GPT-5 Codex", provider: .codex, isDefault: true),
                ]
                guard let provider else { return all }
                return all.filter { $0.provider == provider }
            },
            getTurnDiff: { threadID, fromCount, toCount in
                ConnectTurnDiffResult(threadId: threadID.uuidString, fromTurnCount: fromCount, toTurnCount: toCount, diff: "")
            },
            getFullThreadDiff: { threadID, toCount in
                ConnectTurnDiffResult(threadId: threadID.uuidString, fromTurnCount: 0, toTurnCount: toCount, diff: "")
            },
            focusThread: { _ in true },
            vcsStatus: { _ in .object(["clean": .bool(true)]) },
            vcsRefs: { _ in .object(["refs": .array([])]) },
            defaultModelSelection: { ModelSelection(provider: .agy, modelID: "gemini-2.5-pro") },
            defaultRuntimeMode: { _ in .approvalRequired },
            isCLISkillDisabled: { false }
        )
        let server = LocalCLIControlServer(
            bridge: bridge,
            discoveryFileURL: tmpDir.appendingPathComponent("cli-control.json"),
            adminToken: "test-admin-token"
        )
        return (server, engine, tmpDir)
    }

    private func makeRequest(
        method: String,
        path: String,
        token: String?,
        callerHeader: String? = nil,
        body: [String: Any]? = nil
    ) -> ParsedHTTPRequest {
        var headers: [String: String] = [:]
        if let token { headers["authorization"] = "Bearer \(token)" }
        if let callerHeader { headers["x-dif-caller-thread-id"] = callerHeader }
        let bodyData = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return ParsedHTTPRequest(
            method: method,
            target: path,
            path: path,
            queryItems: [:],
            headers: headers,
            body: bodyData
        )
    }

    func testLocalCLIControlServerEnforcesAuthAndChildSecurityRules() async throws {
        let (server, engine, tmpDir) = try await makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 1. Unauthorized request rejected with 401.
        let unauth = await server.handleHTTPRequest(makeRequest(method: "GET", path: "/api/cli/status", token: nil))
        XCTAssertEqual(unauth.status, 401)

        // Create parent (initially cliControlMode .off to verify opt-in gate), sibling (fullAccess, enabled), and readOnlyThread (readOnly, enabled).
        let parent = try await engine.createSpawnedChildThread(
            title: "Parent Session",
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            cliControlMode: .off,
            spawnedByThreadID: nil
        )
        let sibling = try await engine.createSpawnedChildThread(
            title: "Sibling FullAccess",
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            modelSelection: ModelSelection(provider: .claude, modelID: "claude-sonnet-4-5"),
            runtimeMode: .fullAccess,
            interactionMode: .default,
            cliControlMode: .enabled,
            spawnedByThreadID: nil
        )
        let readOnlyThread = try await engine.createSpawnedChildThread(
            title: "ReadOnly Researcher",
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5-codex"),
            runtimeMode: .readOnly,
            interactionMode: .default,
            cliControlMode: .enabled,
            spawnedByThreadID: nil
        )

        let parentToken = await server.scopedToken(forThreadID: parent.id)
        let siblingToken = await server.scopedToken(forThreadID: sibling.id)
        let readOnlyToken = await server.scopedToken(forThreadID: readOnlyThread.id)

        // 1b. Per-thread dif switch gate: .off blocks everything; .readOnly allows queries & blocks writes; .enabled allows spawn.
        let offStatus = await server.handleHTTPRequest(makeRequest(method: "GET", path: "/api/cli/status", token: parentToken))
        XCTAssertEqual(offStatus.status, 403)
        _ = try await engine.execute(.setCLIControlMode(threadID: parent.id, mode: .readOnly))
        let roCliStatus = await server.handleHTTPRequest(makeRequest(method: "GET", path: "/api/cli/status", token: parentToken))
        XCTAssertEqual(roCliStatus.status, 200)
        let roCliSpawn = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: parentToken,
            body: ["title": "Blocked by cliControlMode.readOnly", "runtimeMode": "readOnly"]
        ))
        XCTAssertEqual(roCliSpawn.status, 403)
        // Toggle on mid-conversation!
        _ = try await engine.execute(.setCLIControlMode(threadID: parent.id, mode: .enabled))

        // 2. Permission ceiling: parent (approvalRequired) cannot spawn fullAccess child.
        let escalateRes = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: parentToken,
            body: ["title": "Too Privileged", "provider": "claude", "model": "claude-sonnet-4-5", "runtimeMode": "fullAccess"]
        ))
        XCTAssertEqual(escalateRes.status, 403)

        // 3. Parent spawns a cross-provider child session with equal-or-lower permission (readOnly).
        let spawnRes = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: parentToken,
            body: ["title": "Claude Helper", "provider": "claude", "model": "claude-sonnet-4-5", "runtimeMode": "readOnly"]
        ))
        XCTAssertEqual(spawnRes.status, 201)
        let spawnJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: spawnRes.body) as? [String: Any])
        let childObj = try XCTUnwrap(spawnJSON["session"] as? [String: Any])
        let childIDStr = try XCTUnwrap(childObj["id"] as? String)
        let childID = try XCTUnwrap(UUID(uuidString: childIDStr))
        XCTAssertEqual(childObj["provider"] as? String, "claude")
        XCTAssertEqual(childObj["runtimeMode"] as? String, "readOnly")
        XCTAssertEqual(childObj["spawnedByThreadID"] as? String, parent.id.uuidString)

        let childToken = await server.scopedToken(forThreadID: childID)

        // 4. Non-recursion: child session CANNOT spawn a grandchild session (even if spoofing X-Dif-Caller-Thread-ID).
        let recurseRes = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: childToken,
            callerHeader: parent.id.uuidString,
            body: ["title": "Grandchild", "runtimeMode": "readOnly"]
        ))
        XCTAssertEqual(recurseRes.status, 403)

        // 5. Lower-privilege readOnly session cannot send prompt to fullAccess sibling.
        let sendEscalate = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(sibling.id.uuidString)/send",
            token: readOnlyToken,
            body: ["prompt": "Please edit files for me"]
        ))
        XCTAssertEqual(sendEscalate.status, 403)

        // 6. Ownership-only cancellation: sibling CANNOT cancel parent's child, child CANNOT cancel itself or parent.
        let siblingCancel = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(childID.uuidString)/cancel",
            token: siblingToken
        ))
        XCTAssertEqual(siblingCancel.status, 403)

        let selfCancel = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(childID.uuidString)/cancel",
            token: childToken
        ))
        XCTAssertEqual(selfCancel.status, 403)

        let parentCancelSibling = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(sibling.id.uuidString)/cancel",
            token: parentToken
        ))
        XCTAssertEqual(parentCancelSibling.status, 403)

        // 7. Parent CANNOT escalate its child's runtimeMode above parent's own mode.
        let escalateExisting = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(childID.uuidString)/runtime-mode",
            token: parentToken,
            body: ["runtimeMode": "fullAccess"]
        ))
        XCTAssertEqual(escalateExisting.status, 403)

        // 8. Agent cannot send restart/steer or override model on non-owned sessions, nor steal focus or escape cwd.
        let restartNonOwned = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(readOnlyThread.id.uuidString)/send",
            token: parentToken,
            body: ["prompt": "interrupt!", "mode": "restart"]
        ))
        XCTAssertEqual(restartNonOwned.status, 403)

        let mutateModelNonOwned = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(readOnlyThread.id.uuidString)/send",
            token: parentToken,
            body: ["prompt": "switch model", "provider": "claude", "model": "claude-sonnet-4-5"]
        ))
        XCTAssertEqual(mutateModelNonOwned.status, 403)

        // Read-only caller cannot spawn or send, and status reports canSpawnChild == false.
        let roSpawn = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: readOnlyToken,
            body: ["title": "RO Child", "runtimeMode": "readOnly"]
        ))
        XCTAssertEqual(roSpawn.status, 403)
        let roStatus = await server.handleHTTPRequest(makeRequest(
            method: "GET",
            path: "/api/cli/status",
            token: readOnlyToken
        ))
        XCTAssertEqual(roStatus.status, 200)
        let roStatusJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: roStatus.body) as? [String: Any])
        let roCaller = try XCTUnwrap(roStatusJSON["caller"] as? [String: Any])
        XCTAssertEqual(roCaller["canSpawnChild"] as? Bool, false)

        // Symlinked directory inside workspace with >32 non-existent trailing levels escaping outside workspace must be blocked.
        let escapeLink = tmpDir.appendingPathComponent("escape-link")
        try? FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: "/etc")
        var deepEscape = escapeLink
        for idx in 1...35 {
            deepEscape.appendPathComponent("d\(idx)")
        }
        let symlinkEscapeSpawn = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: parentToken,
            body: ["title": "Symlink Escape", "cwd": deepEscape.path, "runtimeMode": "readOnly"]
        ))
        XCTAssertEqual(symlinkEscapeSpawn.status, 403)

        // Plan mode caller is blocked on mutating CLI operations even when runtimeMode is fullAccess.
        _ = try await engine.execute(.setInteractionMode(threadID: sibling.id, interactionMode: .plan))
        let planSpawn = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: siblingToken,
            body: ["title": "Plan Blocked", "runtimeMode": "readOnly"]
        ))
        XCTAssertEqual(planSpawn.status, 403)
        let planRename = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(sibling.id.uuidString)/rename",
            token: siblingToken,
            body: ["title": "Should Fail"]
        ))
        XCTAssertEqual(planRename.status, 403)
        _ = try await engine.execute(.setInteractionMode(threadID: sibling.id, interactionMode: .default))

        // Child session with equal runtimeMode cannot send messages to unrelated peer sessions.
        let peerSession = try await engine.createSpawnedChildThread(
            title: "Peer Approval",
            projectID: nil,
            repoRootPath: tmpDir.path,
            worktreePath: tmpDir.path,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            spawnedByThreadID: nil
        )
        let equalChildSpawn = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: parentToken,
            body: ["title": "Equal Child", "runtimeMode": "approvalRequired"]
        ))
        XCTAssertEqual(equalChildSpawn.status, 201)
        let equalChildJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: equalChildSpawn.body) as? [String: Any])
        let equalChildID = try XCTUnwrap(UUID(uuidString: (equalChildJSON["session"] as? [String: Any])?["id"] as? String ?? ""))
        let equalChildToken = await server.scopedToken(forThreadID: equalChildID)
        let childPeerSend = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(peerSession.id.uuidString)/send",
            token: equalChildToken,
            body: ["prompt": "peer command"]
        ))
        XCTAssertEqual(childPeerSend.status, 403)
        _ = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(equalChildID.uuidString)/cancel",
            token: parentToken,
            body: ["delete": true]
        ))

        let agentFocus = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(childID.uuidString)/focus",
            token: parentToken
        ))
        XCTAssertEqual(agentFocus.status, 403)

        let badCwdSpawn = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/spawn",
            token: parentToken,
            body: ["title": "Outside", "cwd": "/etc", "runtimeMode": "readOnly"]
        ))
        XCTAssertEqual(badCwdSpawn.status, 403)

        // 9. Parent downgrade cascades down to clamp spawned children (both runtimeMode and cliControlMode).
        _ = try await engine.execute(.setCLIControlMode(threadID: parent.id, mode: .off))
        let offChild = await engine.thread(id: childID)
        XCTAssertEqual(offChild?.cliControlMode, .off)
        _ = try await engine.execute(.setCLIControlMode(threadID: parent.id, mode: .enabled))
        _ = try await engine.execute(.setRuntimeMode(threadID: parent.id, runtimeMode: .disabled))
        let clampedChild = await engine.thread(id: childID)
        XCTAssertEqual(clampedChild?.runtimeMode, .disabled)
        // Disabled parent is blocked from non-status endpoints.
        let disabledList = await server.handleHTTPRequest(makeRequest(
            method: "GET",
            path: "/api/cli/sessions",
            token: parentToken
        ))
        XCTAssertEqual(disabledList.status, 403)
        // Restore parent mode to verify cancel+delete and token revocation.
        _ = try await engine.execute(.setRuntimeMode(threadID: parent.id, runtimeMode: .approvalRequired))

        // 10. Parent CAN cancel & delete the child session IT created, revoking its token.
        let ownerCancel = await server.handleHTTPRequest(makeRequest(
            method: "POST",
            path: "/api/cli/sessions/\(childID.uuidString)/cancel",
            token: parentToken,
            body: ["delete": true]
        ))
        XCTAssertEqual(ownerCancel.status, 200)
        let deletedChild = await engine.thread(id: childID)
        XCTAssertNil(deletedChild)
        let revokedTokenCheck = await server.handleHTTPRequest(makeRequest(
            method: "GET",
            path: "/api/cli/status",
            token: childToken
        ))
        XCTAssertEqual(revokedTokenCheck.status, 401)
    }

    @MainActor
    func testPerProjectAgentComposerDefaultsPersistIndependently() {
        let suiteName = "LocalCLIControlTests.PerProjectComposer.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let customPreset = settings.addReviewPromptPreset(name: "严格安全审查", prompt: "Check security.")
        let projectA = "/tmp/dif-composer-project-a"
        let projectB = "/tmp/dif-composer-project-b"
        let projectC = "/tmp/dif-composer-project-c"

        // Enabling auto-review on Project A automatically enables dif CLI control (.enabled).
        settings.updateAgentAutoReviewConfig(enabled: true, promptPresetID: customPreset.id, forProjectPath: projectA)
        // Setting Project B to read-only CLI mode stays isolated from Project A.
        settings.updateAgentCLIControlMode(.readOnly, forProjectPath: projectB)

        XCTAssertEqual(
            settings.agentComposerDefaults(forProjectPath: projectA),
            ProjectAgentComposerDefaults(cliControlMode: .enabled, autoReviewOnFinish: true, autoReviewPromptPresetID: customPreset.id)
        )
        XCTAssertEqual(
            settings.agentComposerDefaults(forProjectPath: projectB),
            ProjectAgentComposerDefaults(cliControlMode: .readOnly, autoReviewOnFinish: false, autoReviewPromptPresetID: nil)
        )
        XCTAssertEqual(settings.agentComposerDefaults(forProjectPath: projectC), .default)

        // Persist and reload from UserDefaults.
        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(
            reloaded.agentComposerDefaults(forProjectPath: projectA),
            ProjectAgentComposerDefaults(cliControlMode: .enabled, autoReviewOnFinish: true, autoReviewPromptPresetID: customPreset.id)
        )
        XCTAssertEqual(
            reloaded.agentComposerDefaults(forProjectPath: projectB),
            ProjectAgentComposerDefaults(cliControlMode: .readOnly, autoReviewOnFinish: false, autoReviewPromptPresetID: nil)
        )
        XCTAssertEqual(reloaded.agentComposerDefaults(forProjectPath: projectC), .default)

        // Lowering Project A CLI mode below .enabled disables auto-review on Project A only.
        reloaded.updateAgentCLIControlMode(.readOnly, forProjectPath: projectA)
        XCTAssertEqual(
            reloaded.agentComposerDefaults(forProjectPath: projectA),
            ProjectAgentComposerDefaults(cliControlMode: .readOnly, autoReviewOnFinish: false, autoReviewPromptPresetID: customPreset.id)
        )
        XCTAssertEqual(
            reloaded.agentComposerDefaults(forProjectPath: projectB),
            ProjectAgentComposerDefaults(cliControlMode: .readOnly, autoReviewOnFinish: false, autoReviewPromptPresetID: nil)
        )

        // Deleting a referenced review prompt preset clears stale preset references.
        reloaded.deleteReviewPromptPreset(id: customPreset.id)
        XCTAssertNil(reloaded.agentComposerDefaults(forProjectPath: projectA).autoReviewPromptPresetID)
    }

    @MainActor
    func testCloseDiscardAndScratchSessionComposerDefaultsIsolation() {
        let suiteName = "LocalCLIControlTests.CloseDiscardScratch.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let customPreset = settings.addReviewPromptPreset(name: "快速审查", prompt: "Quick review.")
        let projectA = "/tmp/dif-close-project-a"
        let projectB = "/tmp/dif-close-project-b"
        settings.updateAgentAutoReviewConfig(enabled: true, promptPresetID: customPreset.id, forProjectPath: projectA)

        // 1. Closing a draft or real thread from another project restores active project's remembered defaults.
        let vm = AgentWorkspaceViewModel()
        vm.activeRepoRootPath = projectA
        vm.onResolveProjectComposerDefaults = { path in
            settings.agentComposerDefaults(forProjectPath: path)
        }
        vm.beginNewDraft(
            projectID: nil,
            repoRootPath: projectB,
            worktreePath: projectB,
            createNewWorktree: false,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            personaID: nil,
            cliControlMode: .readOnly,
            autoReviewOnFinish: false,
            autoReviewPromptPresetID: nil
        )
        XCTAssertEqual(vm.selectedCLIControlMode, .readOnly)
        XCTAssertFalse(vm.selectedAutoReviewOnFinish)

        XCTAssertEqual(vm.closeActiveSession(), .closedDraft)
        XCTAssertEqual(vm.selectedCLIControlMode, .enabled)
        XCTAssertTrue(vm.selectedAutoReviewOnFinish)
        XCTAssertEqual(vm.selectedAutoReviewPromptPresetID, customPreset.id)

        // 2. Discarding the only draft also restores active project's remembered defaults.
        vm.beginNewDraft(
            projectID: nil,
            repoRootPath: projectB,
            worktreePath: projectB,
            createNewWorktree: false,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            personaID: nil,
            cliControlMode: .off,
            autoReviewOnFinish: false,
            autoReviewPromptPresetID: nil
        )
        let draftID = vm.activeDraftID!
        vm.discardDraft(draftID)
        XCTAssertEqual(vm.selectedCLIControlMode, .enabled)
        XCTAssertTrue(vm.selectedAutoReviewOnFinish)
        XCTAssertEqual(vm.selectedAutoReviewPromptPresetID, customPreset.id)

        // 3. Closing a real thread with different controls restores active project's remembered defaults.
        let otherThread = AgentThreadRecord(
            id: UUID(),
            title: "Other Thread",
            projectID: nil,
            repoRootPath: projectB,
            worktreePath: projectB,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            cliControlMode: .off,
            autoReviewOnFinish: false,
            autoReviewPromptPresetID: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        vm.threads = [otherThread]
        vm.selectRealThread(otherThread.id)
        vm.selectedCLIControlMode = .off
        vm.selectedAutoReviewOnFinish = false
        vm.selectedAutoReviewPromptPresetID = nil

        XCTAssertEqual(vm.closeActiveSession(), .closedThread)
        XCTAssertEqual(vm.selectedCLIControlMode, .enabled)
        XCTAssertTrue(vm.selectedAutoReviewOnFinish)
        XCTAssertEqual(vm.selectedAutoReviewPromptPresetID, customPreset.id)

        // 4. Scratch (no-project) draft/thread resolves nil project path and never pollutes or overwrites projectA.
        let scratchPath = AppStore.createScratchWorkspaceDirectory()
        defer { try? FileManager.default.removeItem(atPath: scratchPath) }
        let scratchDraft = AgentDraftThread(
            id: UUID(),
            projectID: nil,
            repoRootPath: nil,
            worktreePath: scratchPath,
            createNewWorktree: false,
            draftText: "",
            pendingAttachments: [],
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            personaID: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
        let resolvedDraftPath = AppStore.resolveComposerDefaultsProjectPath(
            threadID: nil,
            threads: [],
            activeDraft: scratchDraft,
            activeRepoRootPath: projectA,
            currentProjectPath: projectA
        )
        XCTAssertNil(resolvedDraftPath)

        let scratchThread = AgentThreadRecord(
            id: UUID(),
            title: "Scratch Session",
            projectID: nil,
            repoRootPath: nil,
            worktreePath: scratchPath,
            modelSelection: ModelSelection(provider: .agy, modelID: "gemini-2.5-pro"),
            runtimeMode: .approvalRequired,
            interactionMode: .default,
            createdAt: Date(),
            updatedAt: Date()
        )
        let resolvedThreadPath = AppStore.resolveComposerDefaultsProjectPath(
            threadID: scratchThread.id,
            threads: [scratchThread],
            activeDraft: nil,
            activeRepoRootPath: projectA,
            currentProjectPath: projectA
        )
        XCTAssertNil(resolvedThreadPath)

        // Empty composer (no thread, no draft) resolves active project path.
        let resolvedEmptyComposerPath = AppStore.resolveComposerDefaultsProjectPath(
            threadID: nil,
            threads: [],
            activeDraft: nil,
            activeRepoRootPath: projectA,
            currentProjectPath: projectA
        )
        XCTAssertEqual(resolvedEmptyComposerPath, projectA)

        settings.updateAgentCLIControlMode(.off, forProjectPath: resolvedDraftPath)
        XCTAssertEqual(settings.projectAgentComposerDefaults.count, 1)
        XCTAssertEqual(
            settings.agentComposerDefaults(forProjectPath: projectA),
            ProjectAgentComposerDefaults(cliControlMode: .enabled, autoReviewOnFinish: true, autoReviewPromptPresetID: customPreset.id)
        )
    }
}
