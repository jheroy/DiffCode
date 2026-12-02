import Foundation
import XCTest
@testable import DifKit

final class ThreadTitleServiceTests: XCTestCase {
    private let fm = FileManager.default
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs {
            try? fm.removeItem(at: dir)
        }
        tempDirs.removeAll()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("dif-title-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeExecutable(_ body: String, name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // MARK: - Prompt Construction

    func testBuildPromptInitialRegenerateForkAndCustomInstructions() {
        let initial = ThreadTitleService.buildPrompt(
            userMessage: AgentPromptContextEnvelope.wrap(
                context: "# Persona: Architect",
                userMessage: "Fix SSH agent forwarding dropping after sleep"
            ),
            projectTitle: "DiffCode",
            attachmentNames: ["ssh_config.txt"]
        )
        XCTAssertTrue(initial.contains("3-8 words, fewer than 40 characters."))
        XCTAssertTrue(initial.contains(#"Never include the project name ("DiffCode")"#))
        XCTAssertTrue(initial.contains("Fix SSH agent forwarding dropping after sleep"))
        XCTAssertFalse(initial.contains("# Persona: Architect"))
        XCTAssertTrue(initial.contains("Attachment metadata:\n- ssh_config.txt"))

        let regenerated = ThreadTitleService.buildPrompt(
            userMessage: "USER:\nAdd dark mode toggle\n\nASSISTANT:\nUpdated SettingsView",
            assistantPreview: "Added theme picker to Preferences.",
            previousTitle: "Settings UI",
            projectTitle: "DiffCode",
            forkSourceTitle: "Preferences Redesign",
            customInstructions: "Use Title Case and prefix with [UI]"
        )
        XCTAssertTrue(regenerated.contains(#"The previous title was "Settings UI"."#))
        XCTAssertFalse(regenerated.contains("fewer than 40 characters"))
        XCTAssertTrue(regenerated.contains("Title instructions from the user:\nUse Title Case and prefix with [UI]"))
        XCTAssertTrue(regenerated.contains(#"This thread is a fork of the thread "Preferences Redesign"."#))
        XCTAssertTrue(regenerated.contains("Assistant preview:\nAdded theme picker to Preferences."))
    }

    // MARK: - Response Parsing & Heuristic Fallback

    func testParseResponseJSONMarkdownFencesAndCleanup() {
        let jsonRes = ThreadTitleService.parseResponse(
            #"{"title":"Fix SSH Agent Forwarding","needsRefinement":false}"#,
            projectTitle: "DiffCode"
        )
        XCTAssertEqual(jsonRes, ThreadTitleGenerationResult(title: "Fix SSH Agent Forwarding", needsRefinement: false))

        let refineRes = ThreadTitleService.parseResponse(
            #"""
            ```json
            {"title": "[DiffCode] \"Investigate Login Crash!\"", "needsRefinement": true}
            ```
            """#,
            projectTitle: "DiffCode"
        )
        XCTAssertEqual(refineRes, ThreadTitleGenerationResult(title: "Investigate Login Crash", needsRefinement: true))

        let proseAndJSON = ThreadTitleService.parseResponse(
            """
            Here is the title you asked for:
            {"title": "DiffCode: Add Mermaid Diagram Renderer.", "needsRefinement": false}
            """,
            projectTitle: "DiffCode"
        )
        XCTAssertEqual(proseAndJSON, ThreadTitleGenerationResult(title: "Add Mermaid Diagram Renderer", needsRefinement: false))

        let plainLine = ThreadTitleService.parseResponse(
            "Title: “DiffCode - Refactor Sidebar Layout?”\nExtra commentary ignored",
            projectTitle: "DiffCode"
        )
        XCTAssertEqual(plainLine, ThreadTitleGenerationResult(title: "Refactor Sidebar Layout", needsRefinement: false))

        let tooLong = ThreadTitleService.parseResponse(
            #"{"title":"This is an extraordinarily long generated thread title that should be truncated cleanly on word boundaries"}"#,
            projectTitle: nil
        )
        XCTAssertNotNil(tooLong)
        XCTAssertLessThanOrEqual(tooLong?.title.count ?? 999, ThreadTitleService.maxParsedTitleChars)
        XCTAssertTrue(tooLong?.title.hasSuffix("…") == true)

        XCTAssertNil(ThreadTitleService.parseResponse(#"{"title":"title"}"#, projectTitle: nil))
        XCTAssertNil(ThreadTitleService.parseResponse(#"{"title":"New Thread"}"#, projectTitle: nil))
        XCTAssertNil(ThreadTitleService.parseResponse("   \n  ", projectTitle: nil))
    }

    func testHeuristicFallbackTitleAndPlaceholderDetection() {
        XCTAssertTrue(AgentThreadRecord.isPlaceholderTitle(""))
        XCTAssertTrue(AgentThreadRecord.isPlaceholderTitle("   "))
        XCTAssertTrue(AgentThreadRecord.isPlaceholderTitle("New Thread"))
        XCTAssertTrue(AgentThreadRecord.isPlaceholderTitle("new thread"))
        XCTAssertTrue(AgentThreadRecord.isPlaceholderTitle("New Agent Thread"))
        XCTAssertTrue(AgentThreadRecord.isPlaceholderTitle("新建会话"))
        XCTAssertTrue(AgentThreadRecord.isPlaceholderTitle("新建 Agent 会话"))
        XCTAssertTrue(AgentThreadRecord.isPlaceholderTitle("Side Chat"))
        XCTAssertFalse(AgentThreadRecord.isPlaceholderTitle("Fix login bug"))
        XCTAssertFalse(AgentThreadRecord.isPlaceholderTitle("Side Chat: func syncViewer()"))

        XCTAssertNil(ThreadTitleService.heuristicFallbackTitle(from: "fix", projectTitle: nil))
        XCTAssertNil(ThreadTitleService.heuristicFallbackTitle(from: "fix this", projectTitle: nil))
        XCTAssertNil(ThreadTitleService.heuristicFallbackTitle(from: "https://github.com/org/repo/pull/12", projectTitle: nil))
        XCTAssertNil(ThreadTitleService.heuristicFallbackTitle(from: "/compact", projectTitle: nil))

        let fallback = ThreadTitleService.heuristicFallbackTitle(
            from: "## [DiffCode] Fix OAuth token refresh race condition on window wake.",
            projectTitle: "DiffCode"
        )
        XCTAssertNotNil(fallback)
        XCTAssertFalse(fallback?.contains("DiffCode") == true)
        XCTAssertLessThanOrEqual(fallback?.count ?? 999, ThreadTitleService.maxHeuristicTitleChars)

        let chineseFallback = ThreadTitleService.heuristicFallbackTitle(
            from: "修复侧边栏树形展开卡顿问题",
            projectTitle: nil
        )
        XCTAssertEqual(chineseFallback, "修复侧边栏树形展开卡顿问题")
    }

    // MARK: - Model Selection Resolution & Generation

    func testResolveModelSelectionAndGenerateTitle() async throws {
        let agyUnhealthy = ProviderHealthStatus(provider: .agy, instanceID: "agy-default", isInstalled: true, isAuthenticated: false, transportKind: .acp)
        let claudeHealthy = ProviderHealthStatus(provider: .claude, instanceID: "claude-default", isInstalled: true, isAuthenticated: true, transportKind: .cliStreamJson)
        let codexHealthy = ProviderHealthStatus(provider: .codex, instanceID: "codex-default", isInstalled: true, isAuthenticated: true, transportKind: .jsonRpcStdio)

        let preferred = ModelSelection(provider: .claude, modelID: "claude-haiku-4-5")
        let threadSel = ModelSelection(provider: .codex, modelID: "gpt-5")

        // 1. Preferred healthy wins
        XCTAssertEqual(
            ThreadTitleService.resolveModelSelection(preferred: preferred, threadSelection: threadSel, installedProviders: [agyUnhealthy, claudeHealthy, codexHealthy]),
            preferred
        )

        // 2. Unhealthy preferred falls back to healthy threadSelection
        let unhealthyPreferred = ModelSelection(provider: .agy, modelID: "gemini-2.5-flash")
        XCTAssertEqual(
            ThreadTitleService.resolveModelSelection(preferred: unhealthyPreferred, threadSelection: threadSel, installedProviders: [agyUnhealthy, claudeHealthy, codexHealthy]),
            threadSel
        )

        // 3. Unhealthy threadSelection falls back to first healthy provider
        let unhealthyThread = ModelSelection(provider: .agy)
        XCTAssertEqual(
            ThreadTitleService.resolveModelSelection(preferred: nil, threadSelection: unhealthyThread, installedProviders: [agyUnhealthy, claudeHealthy]),
            ModelSelection(provider: .claude, instanceID: "claude-default")
        )

        // 4. Offline / none healthy returns nil
        XCTAssertNil(
            ThreadTitleService.resolveModelSelection(preferred: preferred, threadSelection: threadSel, installedProviders: [agyUnhealthy])
        )

        // 5. generateTitle passes resolved selection & strips non-existent cwd
        let missingCwd = URL(fileURLWithPath: "/tmp/nonexistent-cwd-\(UUID().uuidString)")
        let generated = await ThreadTitleService.generateTitle(
            userMessage: "Add thread title settings",
            projectTitle: "DiffCode",
            preferredModelSelection: preferred,
            threadModelSelection: threadSel,
            installedProviders: [claudeHealthy],
            cwd: missingCwd
        ) { _, selection, cwd, _ in
            XCTAssertEqual(selection, preferred)
            XCTAssertNil(cwd)
            return #"{"title":"Add Thread Title Settings","needsRefinement":false}"#
        }
        XCTAssertEqual(generated, ThreadTitleGenerationResult(title: "Add Thread Title Settings", needsRefinement: false))
    }

    func testWorktreeSlugPromptSanitizationAndGeneration() async throws {
        // 1. Prompt builder enforces English lowercase kebab-case rules & includes additional user instructions
        let prompt = ThreadTitleService.buildWorktreeSlugPrompt(
            userMessage: "修复 opencode 404 报错并统一表格复制按钮样式",
            projectTitle: "DiffCode",
            attachmentNames: ["screenshot.png"],
            customInstructions: "Use short imperative verb prefix."
        )
        XCTAssertTrue(prompt.contains("Return JSON with a single key branch"))
        XCTAssertTrue(prompt.contains("lowercase ASCII words"))
        XCTAssertTrue(prompt.contains("screenshot.png"))
        XCTAssertTrue(prompt.contains("Use short imperative verb prefix."))

        // 2. Parser handles branch/slug/title JSON keys, fenced markdown, strips project prefix & non-ASCII
        XCTAssertEqual(
            ThreadTitleService.parseWorktreeSlugResponse(
                """
                ```json
                {"branch":"DiffCode: Fix/OpenCode 404 错误!"}
                ```
                """,
                projectTitle: "DiffCode"
            ),
            "fix-opencode-404"
        )
        XCTAssertEqual(
            ThreadTitleService.parseWorktreeSlugResponse(
                #"{"slug":"agent/add-table-copy-capsule"}"#,
                projectTitle: "DiffCode"
            ),
            "add-table-copy-capsule"
        )
        XCTAssertEqual(
            ThreadTitleService.parseWorktreeSlugResponse(
                #"{"title":"Refactor Worktree Branch Naming Pipeline Across Sessions"}"#,
                projectTitle: nil
            )?.count ?? 999,
            ThreadTitleService.maxWorktreeSlugChars - 1 // clean word boundary <= maxWorktreeSlugChars
        )
        XCTAssertNil(ThreadTitleService.parseWorktreeSlugResponse(#"{"branch":"worktree"}"#, projectTitle: nil))
        XCTAssertNil(ThreadTitleService.parseWorktreeSlugResponse(#"{"branch":"你好"}"#, projectTitle: nil))

        // 3. Auto-placeholder detection & offline heuristic fallback
        XCTAssertTrue(ThreadTitleService.isAutoGeneratedWorktreeBranch("agent-mydiffcode-1127-183201"))
        XCTAssertTrue(ThreadTitleService.isAutoGeneratedWorktreeBranch("agent-repo-1127-183201-2"))
        XCTAssertFalse(ThreadTitleService.isAutoGeneratedWorktreeBranch("fix-opencode-404"))
        XCTAssertEqual(ThreadTitleService.heuristicWorktreeSlugFallback(from: "修复 opencode 404 报错"), "opencode-404")
        XCTAssertNil(ThreadTitleService.heuristicWorktreeSlugFallback(from: "帮我重构一下这里"))

        // 4. generateWorktreeSlug reuses Title Generation model selection priority
        let preferred = ModelSelection(provider: .claude, modelID: "claude-haiku-4-5")
        let threadSel = ModelSelection(provider: .codex, modelID: "gpt-5")
        let claudeHealthy = ProviderHealthStatus(provider: .claude, instanceID: "claude-default", isInstalled: true, isAuthenticated: true, transportKind: .cliStreamJson)
        let codexHealthy = ProviderHealthStatus(provider: .codex, instanceID: "codex-default", isInstalled: true, isAuthenticated: true, transportKind: .jsonRpcStdio)

        let slug = await ThreadTitleService.generateWorktreeSlug(
            userMessage: "修复登录竞态",
            projectTitle: "MyDiffCode",
            preferredModelSelection: preferred,
            threadModelSelection: threadSel,
            installedProviders: [codexHealthy, claudeHealthy]
        ) { _, selection, _, _ in
            XCTAssertEqual(selection, preferred)
            return #"{"branch":"fix-login-race"}"#
        }
        XCTAssertEqual(slug, "fix-login-race")

        // 5. Real temporary Git repo: uniqueWorktreeTarget + renameBranch + moveWorktree
        let baseTmp = FileManager.default.temporaryDirectory.appendingPathComponent("wt-ai-name-\(UUID().uuidString)", isDirectory: true)
        let repoDir = baseTmp.appendingPathComponent("SampleRepo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseTmp) }

        _ = try await Git.run(["init", "-q"], in: repoDir)
        _ = try await Git.run(["config", "user.name", "Test"], in: repoDir)
        _ = try await Git.run(["config", "user.email", "test@example.com"], in: repoDir)
        try "hello".write(to: repoDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await Git.run(["add", "README.md"], in: repoDir)
        _ = try await Git.run(["commit", "-q", "-m", "init"], in: repoDir)

        let placeholderBranch = "agent-samplerepo-1127-183201"
        let placeholderWT = Git.defaultWorktreeURL(for: repoDir, branch: placeholderBranch)
        try await Git.addWorktree(in: repoDir, at: placeholderWT, branch: placeholderBranch, createBranch: true)

        // Ensure uniqueWorktreeTarget avoids branch and disk collisions
        let collisionTarget = Git.uniqueWorktreeTarget(
            for: repoDir,
            slug: placeholderBranch,
            existingLocalBranches: [placeholderBranch]
        )
        XCTAssertEqual(collisionTarget.branch, "\(placeholderBranch)-2")

        let renamedTarget = Git.uniqueWorktreeTarget(for: repoDir, slug: "fix-login-race")
        try await Git.renameBranch(placeholderBranch, to: renamedTarget.branch, in: placeholderWT)
        try await Git.moveWorktree(in: repoDir, from: placeholderWT, to: renamedTarget.destination)

        XCTAssertFalse(FileManager.default.fileExists(atPath: placeholderWT.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamedTarget.destination.path))
        let checkedOut = await Worktree.currentBranch(in: renamedTarget.destination)
        XCTAssertEqual(checkedOut, "fix-login-race")
    }

    // MARK: - ProviderInstanceConfig Backward Compatibility & Registry One-Shot

    func testProviderInstanceConfigBackwardCompatibleCodableAndCustomModels() async throws {
        // Legacy JSON missing all 11 new fields decodes cleanly
        let legacyJSON = """
        {
          "id": "legacy-agy",
          "kind": "agy",
          "label": "Antigravity",
          "customArguments": [],
          "authMethod": "oauthPersonal",
          "environmentOverrides": {},
          "isEnabled": true
        }
        """
        let decodedLegacy = try JSONDecoder().decode(ProviderInstanceConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.id, "legacy-agy")
        XCTAssertNil(decodedLegacy.apiKey)
        XCTAssertNil(decodedLegacy.gcpProject)
        XCTAssertNil(decodedLegacy.gcpLocation)
        XCTAssertNil(decodedLegacy.shadowHomePath)
        XCTAssertNil(decodedLegacy.autoCompactWindow)
        XCTAssertNil(decodedLegacy.idleCompaction)
        XCTAssertNil(decodedLegacy.serverPassword)
        XCTAssertNil(decodedLegacy.acpSource)
        XCTAssertNil(decodedLegacy.acpRegistryAgentID)
        XCTAssertNil(decodedLegacy.acpAuthMethodID)
        XCTAssertEqual(decodedLegacy.customModelIDs, [])

        // Full round-trip with all new fields
        let full = ProviderInstanceConfig(
            id: "full-cfg",
            kind: .acpCustom,
            label: "Custom ACP",
            apiKey: "secret-key",
            gcpProject: "proj-1",
            gcpLocation: "us-central1",
            shadowHomePath: "~/.codex-shadow",
            autoCompactWindow: 300_000,
            idleCompaction: "after_return",
            serverPassword: "pw-1",
            acpSource: "registry",
            acpRegistryAgentID: "devin",
            acpAuthMethodID: "oauth",
            customModelIDs: ["custom-gemini-pro", "existing-model"]
        )
        let encoded = try JSONEncoder().encode(full)
        let roundTripped = try JSONDecoder().decode(ProviderInstanceConfig.self, from: encoded)
        XCTAssertEqual(roundTripped, full)

        // ProviderRegistry.listModels appends non-empty customModelIDs without duplicates
        let dir = try makeTempDir("reg-custom")
        let mockSession = OneShotMockSession()
        let mockDriver = OneShotMockDriver(
            kind: .codex,
            models: [ProviderModelDescriptor(id: "existing-model", name: "Existing", provider: .codex)],
            session: mockSession
        )
        let registry = ProviderRegistry(fileURL: dir.appendingPathComponent("providers.json"), drivers: [.codex: mockDriver])
        try await registry.saveConfigs([
            ProviderInstanceConfig(
                id: "codex-default",
                kind: .codex,
                customModelIDs: ["  ", "existing-model", "custom-claude-opus", "custom-gemini-pro"]
            ),
        ])

        let listed = try await registry.listModels(for: .codex)
        XCTAssertEqual(listed.map(\.id), ["existing-model", "custom-claude-opus", "custom-gemini-pro"])
        XCTAssertEqual(listed[1].contextWindow, 200_000)
        XCTAssertEqual(listed[2].contextWindow, 1_048_576)

        // generateOneShotText collects chunks, trims, and closes session via defer
        await mockSession.setMode(.respond("  \"Concise Title\" \n"))
        let output = try await registry.generateOneShotText(
            prompt: "Summarize",
            modelSelection: ModelSelection(provider: .codex, modelID: "existing-model"),
            cwd: dir
        )
        XCTAssertEqual(output, "\"Concise Title\"")
        let closeCount = await mockSession.closeCount
        XCTAssertEqual(closeCount, 1)

        // Timeout cleanly cancels, throws timedOut, and still closes session
        await mockSession.setMode(.hang)
        do {
            _ = try await registry.generateOneShotText(
                prompt: "Hang",
                modelSelection: ModelSelection(provider: .codex),
                cwd: dir,
                timeoutSeconds: 0.1
            )
            XCTFail("Expected timeout")
        } catch let error as ProviderDriverError {
            XCTAssertEqual(error, .timedOut(.codex, operation: "one-shot generation"))
        }
        let closeCountAfterTimeout = await mockSession.closeCount
        XCTAssertEqual(closeCountAfterTimeout, 2)
    }

    // MARK: - Driver Config Extensions & Path Expansion

    func testDriversHonorNewConfigFieldsAndEnvironmentOverrides() async throws {
        let dir = try makeTempDir("drivers")
        let fakeBin = try makeExecutable("#!/bin/sh\necho 1.5.18\n", name: "agy", in: dir)

        // 1. Antigravity: apiKey, gcpProject, gcpLocation, probeHealth
        let agyDriver = AntigravityDriver(
            baseSupportDirectory: dir,
            userHome: dir.path,
            searchPaths: [dir.path],
            versionQuery: { _ in "1.5.18" }
        )
        let agyKeyCfg = ProviderInstanceConfig(
            id: "agy-key",
            kind: .agy,
            executablePath: fakeBin.path,
            authMethod: .geminiApiKey,
            apiKey: "cfg-gemini-key"
        )
        let agyKeyEnv = AntigravityDriver.sanitizedEnvironment(
            baseEnvironment: [:],
            config: agyKeyCfg,
            profileDirectory: dir.appendingPathComponent("p1")
        )
        XCTAssertEqual(agyKeyEnv["GEMINI_API_KEY"], "cfg-gemini-key")
        let agyKeyHealth = await agyDriver.probeHealth(config: agyKeyCfg)
        XCTAssertTrue(agyKeyHealth.isAuthenticated)

        let agyPlatformCfg = ProviderInstanceConfig(
            id: "agy-platform",
            kind: .agy,
            executablePath: fakeBin.path,
            authMethod: .agentPlatform,
            apiKey: "express-key",
            gcpProject: "my-gcp-proj",
            gcpLocation: "us-central1"
        )
        let agyPlatformEnv = AntigravityDriver.sanitizedEnvironment(
            baseEnvironment: [:],
            config: agyPlatformCfg,
            profileDirectory: dir.appendingPathComponent("p2")
        )
        XCTAssertEqual(agyPlatformEnv["GEMINI_API_KEY"], "express-key")
        XCTAssertEqual(agyPlatformEnv["GOOGLE_CLOUD_PROJECT"], "my-gcp-proj")
        XCTAssertEqual(agyPlatformEnv["VERTEXAI_PROJECT"], "my-gcp-proj")
        XCTAssertEqual(agyPlatformEnv["GOOGLE_CLOUD_LOCATION"], "us-central1")
        XCTAssertEqual(agyPlatformEnv["VERTEXAI_LOCATION"], "us-central1")
        let agyPlatformHealth = await agyDriver.probeHealth(config: agyPlatformCfg)
        XCTAssertTrue(agyPlatformHealth.isAuthenticated)

        let agyBizMissingLoc = ProviderInstanceConfig(
            id: "agy-biz-incomplete",
            kind: .agy,
            executablePath: fakeBin.path,
            authMethod: .oauthBusiness,
            gcpProject: "biz-proj"
        )
        let agyBizIncompleteHealth = await agyDriver.probeHealth(config: agyBizMissingLoc)
        XCTAssertFalse(agyBizIncompleteHealth.isAuthenticated)

        let agyBizReady = ProviderInstanceConfig(
            id: "agy-biz-ready",
            kind: .agy,
            executablePath: fakeBin.path,
            authMethod: .oauthBusiness,
            gcpProject: "biz-proj",
            gcpLocation: "europe-west1"
        )
        let agyProfile = try agyDriver.prepareProfile(for: agyBizReady)
        try Data("{}".utf8).write(to: agyProfile.appendingPathComponent("antigravity-acp/acp_token.json"))
        let agyBizHealth = await agyDriver.probeHealth(config: agyBizReady)
        XCTAssertTrue(agyBizHealth.isAuthenticated)

        // 2. Codex: shadowHomePath + tilde expansion + explicit environmentOverrides win
        let codexDriver = CodexDriver(searchPaths: [dir.path])
        let codexCfg = ProviderInstanceConfig(
            id: "codex-shadow",
            kind: .codex,
            isolatedHomePath: dir.appendingPathComponent("shared-codex").path,
            shadowHomePath: "~/shadow-codex-test"
        )
        let expectedShadow = (Sandbox.realHome as NSString).appendingPathComponent("shadow-codex-test")
        XCTAssertEqual(codexDriver.resolvedCodexHome(config: codexCfg).path, expectedShadow)
        XCTAssertEqual(codexDriver.buildEnvironment(config: codexCfg)["CODEX_HOME"], expectedShadow)

        var codexOverrideCfg = codexCfg
        codexOverrideCfg.environmentOverrides["CODEX_HOME"] = dir.appendingPathComponent("override-codex").path
        XCTAssertEqual(
            codexDriver.buildEnvironment(config: codexOverrideCfg)["CODEX_HOME"],
            dir.appendingPathComponent("override-codex").path
        )

        // 3. Claude: autoCompactWindow, idleCompaction, tilde expansion
        let claudeDriver = ClaudeDriver(searchPaths: [dir.path])
        let claudeCfg = ProviderInstanceConfig(
            id: "claude-compact",
            kind: .claude,
            isolatedHomePath: "~/.claude-work",
            autoCompactWindow: 350_000,
            idleCompaction: "after_return"
        )
        let claudeEnv = claudeDriver.buildEnvironment(config: claudeCfg)
        XCTAssertEqual(claudeEnv["CLAUDE_CONFIG_DIR"], (Sandbox.realHome as NSString).appendingPathComponent(".claude-work"))
        XCTAssertEqual(claudeEnv["CLAUDE_CODE_AUTO_COMPACT_WINDOW"], "350000")
        XCTAssertEqual(claudeEnv["CLAUDE_IDLE_COMPACTION_MODE"], "after_return")

        let invalidCompactCfg = ProviderInstanceConfig(id: "claude-bad", kind: .claude, autoCompactWindow: 0, idleCompaction: "default")
        let invalidCompactEnv = claudeDriver.buildEnvironment(config: invalidCompactCfg)
        XCTAssertNil(invalidCompactEnv["CLAUDE_CODE_AUTO_COMPACT_WINDOW"])
        XCTAssertNil(invalidCompactEnv["CLAUDE_IDLE_COMPACTION_MODE"])

        // 4. OpenCode: serverPassword + environmentOverrides precedence
        let ocCfg = ProviderInstanceConfig(id: "oc-1", kind: .opencode, serverPassword: "pw-from-config")
        XCTAssertEqual(OpenCodeDriver.resolvedServerPassword(config: ocCfg), "pw-from-config")
        XCTAssertEqual(OpenCodeDriver.buildEnvironment(config: ocCfg, serverPassword: "pw-from-config")["OPENCODE_SERVER_PASSWORD"], "pw-from-config")

        // 5. GenericACP: acpSource, acpRegistryAgentID, acpAuthMethodID
        let acpExe = try makeExecutable("#!/bin/sh\nexit 0\n", name: "devin", in: dir)
        let acpDriver = GenericACPDriver(kind: .acpCustom, searchPaths: [dir.path])
        let regCfg = ProviderInstanceConfig(
            id: "acp-reg",
            kind: .acpCustom,
            acpSource: "registry",
            acpRegistryAgentID: "devin",
            acpAuthMethodID: "oauth-token"
        )
        XCTAssertEqual(acpDriver.resolveExecutablePath(config: regCfg), acpExe.path)
        let regHealth = await acpDriver.probeHealth(config: regCfg)
        XCTAssertTrue(regHealth.isInstalled)
        XCTAssertEqual(GenericACPDriver.resolvedAuthMethodID(configured: regCfg.acpAuthMethodID), "oauth-token")

        let missingRegCfg = ProviderInstanceConfig(id: "acp-missing-id", kind: .acpCustom, acpSource: "registry")
        let missingRegHealth = await acpDriver.probeHealth(config: missingRegCfg)
        XCTAssertFalse(missingRegHealth.isInstalled)
    }

    // MARK: - OrchestrationEngine.renameThread & Settings Persistence

    func testOrchestrationEngineRenameThreadAndThreadRecordDecode() async throws {
        let dir = try makeTempDir("orch-rename")
        let store = ThreadStore(directoryURL: dir.appendingPathComponent("threads"))
        let checkpoints = CheckpointService(storageRootURL: dir.appendingPathComponent("checkpoints"))
        let engine = OrchestrationEngine(threadStore: store, checkpointService: checkpoints)

        let created = try await engine.execute(.createThread(
            id: nil,
            title: nil,
            origin: .chat,
            projectID: nil,
            repoRootPath: dir.path,
            worktreePath: dir.path,
            modelSelection: ModelSelection(provider: .agy),
            runtimeMode: .readOnly,
            interactionMode: .default
        ))
        let thread = try XCTUnwrap(created)
        XCTAssertEqual(thread.title, "New Thread")
        XCTAssertFalse(thread.hasCustomTitle)
        XCTAssertFalse(thread.titleNeedsRefinement)

        let autoRenamed = try await engine.execute(.renameThread(
            threadID: thread.id,
            title: "  Fix Thread Store Decode  ",
            isManual: false
        ))
        XCTAssertEqual(autoRenamed?.title, "Fix Thread Store Decode")
        XCTAssertEqual(autoRenamed?.hasCustomTitle, false)
        XCTAssertEqual(autoRenamed?.titleNeedsRefinement, false)

        let manualRenamed = try await engine.execute(.renameThread(
            threadID: thread.id,
            title: "Custom User Title",
            isManual: true
        ))
        XCTAssertEqual(manualRenamed?.title, "Custom User Title")
        XCTAssertEqual(manualRenamed?.hasCustomTitle, true)

        // Empty title preserves existing title
        let emptyRename = try await engine.execute(.renameThread(
            threadID: thread.id,
            title: "   ",
            isManual: true
        ))
        XCTAssertEqual(emptyRename?.title, "Custom User Title")

        // Reload from ThreadStore verifies persistence
        let reloadedStore = ThreadStore(directoryURL: dir.appendingPathComponent("threads"))
        let reloaded = await reloadedStore.thread(id: thread.id)
        XCTAssertEqual(reloaded?.title, "Custom User Title")
        XCTAssertEqual(reloaded?.hasCustomTitle, true)

        // Legacy AgentThreadRecord JSON without new fields decodes with false defaults
        let legacyThreadJSON = """
        {
          "id": "\(UUID().uuidString)",
          "title": "Legacy Thread",
          "createdAt": 0,
          "updatedAt": 0
        }
        """
        let decodedThread = try JSONDecoder().decode(AgentThreadRecord.self, from: Data(legacyThreadJSON.utf8))
        XCTAssertEqual(decodedThread.title, "Legacy Thread")
        XCTAssertFalse(decodedThread.hasCustomTitle)
        XCTAssertFalse(decodedThread.titleNeedsRefinement)
    }

    @MainActor
    func testSettingsThreadTitlePersistence() {
        let suiteName = "ThreadTitleSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = Settings(defaults: defaults)
        XCTAssertTrue(initial.autoGenerateThreadTitles)
        XCTAssertEqual(initial.threadTitleInstructions, "")
        XCTAssertEqual(initial.threadTitleModelSelectionJSON, "")
        XCTAssertNil(initial.threadTitleModelSelection)

        let customSelection = ModelSelection(provider: .claude, instanceID: "claude-default", modelID: "claude-haiku-4-5")
        initial.autoGenerateThreadTitles = false
        initial.threadTitleInstructions = "Keep titles under 5 words"
        initial.threadTitleModelSelection = customSelection
        initial.save()

        let reloaded = Settings(defaults: defaults)
        XCTAssertFalse(reloaded.autoGenerateThreadTitles)
        XCTAssertEqual(reloaded.threadTitleInstructions, "Keep titles under 5 words")
        XCTAssertEqual(reloaded.threadTitleModelSelection, customSelection)
    }

    func testInputPrefixFallbackCleansInlineTokensAndCandidateTimeoutBudget() throws {
        let imgToken = ImageReferenceCodec.encodeToken(ImageReference(
            attachmentID: UUID(),
            name: "shot.png"
        ))
        let sessToken = SessionReferenceCodec.encodeToken(SessionReference(
            id: UUID(),
            title: "Prev Session"
        ))
        let cleanedFallback = ThreadTitleService.inputPrefixFallbackTitle(
            from: "\(imgToken) \(sessToken) 修复线程存储懒加载问题",
            maxChars: 80
        )
        XCTAssertNotNil(cleanedFallback)
        XCTAssertFalse(cleanedFallback?.contains("⟪dif:") ?? true)
        XCTAssertTrue(cleanedFallback?.contains("修复线程存储懒加载问题") ?? false)

        // Multi-candidate timeout budget splits remaining time instead of multiplying 20s * N
        let t1 = try XCTUnwrap(ThreadTitleService.computeCandidateAttemptTimeout(remainingBudget: 30, remainingCandidates: 4))
        XCTAssertLessThanOrEqual(t1, 15.0)
        XCTAssertGreaterThanOrEqual(t1, 3.0)
        let tLast = try XCTUnwrap(ThreadTitleService.computeCandidateAttemptTimeout(remainingBudget: 8, remainingCandidates: 1))
        XCTAssertEqual(tLast, 8.0, accuracy: 0.01)
        XCTAssertNil(ThreadTitleService.computeCandidateAttemptTimeout(remainingBudget: 0.1, remainingCandidates: 2))
    }
}

// MARK: - Mocks

private final class OneShotMockDriver: T3ProviderDriver, @unchecked Sendable {
    let kind: T3ProviderKind
    let transportKind: ProviderTransportKind = .jsonRpcStdio
    let models: [ProviderModelDescriptor]
    let session: OneShotMockSession

    init(kind: T3ProviderKind, models: [ProviderModelDescriptor], session: OneShotMockSession) {
        self.kind = kind
        self.models = models
        self.session = session
    }

    func probeHealth(config: ProviderInstanceConfig) async -> ProviderHealthStatus {
        ProviderHealthStatus(provider: kind, instanceID: config.id, isInstalled: true, isAuthenticated: true, transportKind: transportKind)
    }

    func listModels(config: ProviderInstanceConfig, cwd: URL?) async throws -> [ProviderModelDescriptor] {
        models
    }

    func startSession(
        config: ProviderInstanceConfig,
        cwd: URL,
        resumeSessionID: String?,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?
    ) async throws -> any T3ProviderSession {
        session
    }
}

private actor OneShotMockSession: T3ProviderSession {
    enum Mode: Sendable {
        case respond(String)
        case hang
    }

    nonisolated let sessionID: String = "oneshot-mock"
    nonisolated let provider: T3ProviderKind = .codex

    private var _mode: Mode = .respond("")
    private var _closeCount = 0

    func setMode(_ mode: Mode) {
        self._mode = mode
    }

    var closeCount: Int { _closeCount }

    func sendPrompt(
        _ prompt: String,
        attachments: [ChatAttachment],
        interactionMode: InteractionMode,
        runtimeMode: RuntimeMode,
        modelSelection: ModelSelection?,
        onDelta: @escaping @Sendable (ProviderStreamDelta) -> Void
    ) async throws {
        switch _mode {
        case .respond(let text):
            onDelta(.messageDelta(String(text.prefix(text.count / 2))))
            onDelta(.messageDelta(String(text.dropFirst(text.count / 2))))
            onDelta(.turnCompleted(stopReason: "end_turn"))
        case .hang:
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
    }

    func steer(_ prompt: String) async throws {}
    func interrupt() async throws {}
    func respondToPermission(requestID: String, decision: RuntimeRequestDecision) async throws {}
    func respondToUserInput(requestID: String, answers: [String: [String]]) async throws {}
    func updateModelSelection(_ selection: ModelSelection) async throws {}
    func close() async {
        _closeCount += 1
    }
}
