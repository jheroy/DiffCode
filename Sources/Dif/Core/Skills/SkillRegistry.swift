import Foundation

/// Scans local skill & persona directories, embeds built-in DiffCode skills and Alma coding personas,
/// and builds provider context preambles.
actor SkillRegistry {
    static let shared = SkillRegistry()

    struct ParsedFrontmatter: Equatable, Sendable {
        var name: String?
        var description: String?
        var summary: String?
        var body: String
    }

    private let userHome: String
    private var cachedBodies: [String: String] = [:]

    init(userHome: String = Sandbox.realHome) {
        self.userHome = userHome
    }

    // MARK: - YAML Frontmatter Parsing

    /// Parses `--- ... ---` YAML frontmatter (`name`, `description`, `summary`) from a markdown file.
    nonisolated static func parseFrontmatter(from markdown: String) -> ParsedFrontmatter {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") else {
            return ParsedFrontmatter(name: nil, description: nil, summary: nil, body: markdown)
        }
        let afterOpening = normalized.dropFirst(4)
        guard let closingRange = afterOpening.range(of: "\n---\n") ?? afterOpening.range(of: "\n---") else {
            return ParsedFrontmatter(name: nil, description: nil, summary: nil, body: markdown)
        }

        let headerBlock = String(afterOpening[..<closingRange.lowerBound])
        let bodyStart = closingRange.upperBound
        let body = String(afterOpening[bodyStart...]).trimmingCharacters(in: .whitespacesAndNewlines)

        var name: String?
        var description: String?
        var summary: String?
        for line in headerBlock.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("name:") {
                name = unquoteYAMLValue(String(trimmed.dropFirst("name:".count)))
            } else if trimmed.hasPrefix("description:") {
                description = unquoteYAMLValue(String(trimmed.dropFirst("description:".count)))
            } else if trimmed.hasPrefix("summary:") {
                summary = unquoteYAMLValue(String(trimmed.dropFirst("summary:".count)))
            }
        }

        return ParsedFrontmatter(name: name, description: description, summary: summary, body: body)
    }

    private static func unquoteYAMLValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
            || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'"))
        {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    // MARK: - Discovery

    /// Lists all built-in and local-directory skills (without eagerly loading external `SKILL.md` bodies).
    func listSkills(repoRootPath: String? = nil) -> [SkillDefinition] {
        var results = Self.builtInSkills
        var seenNames = Set(results.map { $0.name.lowercased() })
        var visitedDirs = Set<String>()
        let fm = FileManager.default

        for (source, rawRootURL) in discoveryDirectories(repoRootPath: repoRootPath) {
            let rootURL = rawRootURL.standardizedFileURL.resolvingSymlinksInPath()
            guard visitedDirs.insert(rootURL.path).inserted else { continue }
            guard fm.fileExists(atPath: rootURL.path) else { continue }
            guard let children = try? fm.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for rawDirURL in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                let resolvedDir = rawDirURL.standardizedFileURL.resolvingSymlinksInPath()
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolvedDir.path, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                let upperSkill = resolvedDir.appendingPathComponent("SKILL.md", isDirectory: false)
                let lowerSkill = resolvedDir.appendingPathComponent("skill.md", isDirectory: false)
                let skillFile = fm.fileExists(atPath: upperSkill.path) ? upperSkill : lowerSkill
                guard fm.fileExists(atPath: skillFile.path),
                      let raw = try? String(contentsOf: skillFile, encoding: .utf8)
                else {
                    continue
                }
                let parsed = Self.parseFrontmatter(from: raw)
                let name = (parsed.name?.isEmpty == false ? parsed.name : nil) ?? rawDirURL.lastPathComponent
                let dedupeKey = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !dedupeKey.isEmpty, seenNames.insert(dedupeKey).inserted else { continue }
                let description = parsed.description ?? parsed.summary ?? "Local skill at \(rawDirURL.lastPathComponent)"
                results.append(
                    SkillDefinition(
                        name: name,
                        description: description,
                        source: source,
                        directoryPath: resolvedDir.path,
                        skillFilePath: skillFile.path,
                        bodyMarkdown: nil,
                        isEnabled: true
                    )
                )
            }
        }

        return results
    }

    /// Loads the full markdown body for a skill on demand.
    func loadBody(for skill: SkillDefinition) -> String? {
        if let body = skill.bodyMarkdown {
            return body
        }
        if let cached = cachedBodies[skill.id] {
            return cached
        }
        guard skill.source != .builtIn,
              let raw = try? String(contentsOfFile: skill.skillFilePath, encoding: .utf8)
        else {
            return nil
        }
        let body = Self.parseFrontmatter(from: raw).body
        cachedBodies[skill.id] = body
        return body
    }

    /// Matches `/skill` or `/prefix` queries against available skills.
    func matchingSkills(forInput input: String, repoRootPath: String? = nil) -> [SkillDefinition] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return [] }
        let token = String(trimmed.dropFirst().prefix(while: { !$0.isWhitespace })).lowercased()
        let all = listSkills(repoRootPath: repoRootPath).filter(\.isEnabled)
        if token.isEmpty {
            return all
        }
        return all.filter { $0.name.lowercased().hasPrefix(token) }
    }

    /// Builds a system-prompt context preamble for providers that do not auto-read `~/.gemini` (Codex, Claude, OpenCode, Pi, etc.).
    func buildContextPreamble(
        for provider: T3ProviderKind,
        activeSkillNames: [String] = [],
        repoRootPath: String? = nil
    ) -> String {
        let all = listSkills(repoRootPath: repoRootPath).filter(\.isEnabled)
        let selected: [SkillDefinition]
        if activeSkillNames.isEmpty {
            selected = all.filter { $0.source == .builtIn }
        } else {
            let wanted = Set(activeSkillNames.map { $0.lowercased() })
            selected = all.filter { wanted.contains($0.name.lowercased()) }
        }

        var lines: [String] = [
            "# DiffCode Skill Context (\(provider.displayName))",
            "Available skills: \(all.map(\.name).joined(separator: ", "))",
            "",
        ]
        for skill in selected {
            lines.append("## Skill: \(skill.name)")
            lines.append(skill.description)
            if let body = loadBody(for: skill), !body.isEmpty {
                lines.append("")
                lines.append(body)
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private func discoveryDirectories(repoRootPath: String?) -> [(SkillSourceKind, URL)] {
        let home = URL(fileURLWithPath: userHome, isDirectory: true)
        var dirs: [(SkillSourceKind, URL)] = [
            (.agentsDir, home.appendingPathComponent(".agents/skills", isDirectory: true)),
            (.claudeDir, home.appendingPathComponent(".claude/skills", isDirectory: true)),
            (.geminiDir, home.appendingPathComponent(".gemini/config/skills", isDirectory: true)),
            (.almaDir, home.appendingPathComponent(".config/alma/skills", isDirectory: true)),
        ]
        if let repoRootPath, !repoRootPath.isEmpty {
            let repo = URL(fileURLWithPath: repoRootPath, isDirectory: true)
            dirs.append((.workspaceLocal, repo.appendingPathComponent(".agent/skills", isDirectory: true)))
            dirs.append((.workspaceLocal, repo.appendingPathComponent(".agents/skills", isDirectory: true)))
            dirs.append((.workspaceLocal, repo.appendingPathComponent(".gemini/skills", isDirectory: true)))
            dirs.append((.workspaceLocal, repo.appendingPathComponent(".diffcode/skills", isDirectory: true)))
        }
        return dirs
    }

    // MARK: - Personas (Alma SOUL.md & Specialist Engineering Roles)

    /// Lists built-in coding-optimized personas plus local overrides/additions from
    /// `~/.config/alma/SOUL.md`, `~/.alma/SOUL.md`, `~/.diffcode/personas/*.md`, and `<repo>/.diffcode/personas/*.md`.
    func listPersonas(repoRootPath: String? = nil) -> [AgentPersonaDefinition] {
        var orderedIDs: [String] = []
        var byID: [String: AgentPersonaDefinition] = [:]

        func upsert(_ persona: AgentPersonaDefinition) {
            if let existing = byID[persona.id] {
                var merged = persona
                merged.isDefault = existing.isDefault || persona.isDefault
                byID[persona.id] = merged
            } else {
                orderedIDs.append(persona.id)
                byID[persona.id] = persona
            }
        }

        for builtIn in Self.builtInPersonas {
            upsert(builtIn)
        }

        let home = URL(fileURLWithPath: userHome, isDirectory: true)
        let almaSoulCandidates: [(String, URL)] = [
            ("alma-soul", home.appendingPathComponent(".config/alma/SOUL.md", isDirectory: false)),
            ("alma-soul-local", home.appendingPathComponent(".alma/SOUL.md", isDirectory: false)),
        ]
        for (id, fileURL) in almaSoulCandidates {
            if let persona = loadPersonaMarkdownFile(at: fileURL, idOverride: id, source: .almaDir) {
                upsert(persona)
            }
        }

        var personaDirs: [(SkillSourceKind, URL)] = [
            (.almaDir, home.appendingPathComponent(".diffcode/personas", isDirectory: true)),
        ]
        if let repoRootPath, !repoRootPath.isEmpty {
            let repo = URL(fileURLWithPath: repoRootPath, isDirectory: true)
            personaDirs.append((.workspaceLocal, repo.appendingPathComponent(".diffcode/personas", isDirectory: true)))
        }

        for (source, dirURL) in personaDirs {
            guard FileManager.default.fileExists(atPath: dirURL.path),
                  let files = try? FileManager.default.contentsOfDirectory(
                      at: dirURL,
                      includingPropertiesForKeys: [.isRegularFileKey],
                      options: [.skipsHiddenFiles]
                  ) else {
                continue
            }
            for fileURL in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where fileURL.pathExtension.lowercased() == "md" {
                let stem = fileURL.deletingPathExtension().lastPathComponent
                if let persona = loadPersonaMarkdownFile(at: fileURL, idOverride: stem, source: source) {
                    upsert(persona)
                }
            }
        }

        return orderedIDs.compactMap { byID[$0] }
    }

    /// Resolves a persona by ID (or returns the default `soul-engineer` persona when `personaID` is nil/empty).
    func persona(id personaID: String?, repoRootPath: String? = nil) -> AgentPersonaDefinition? {
        let all = listPersonas(repoRootPath: repoRootPath)
        if let trimmed = personaID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            if let exact = all.first(where: { $0.id.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                return exact
            }
        }
        return all.first(where: \.isDefault) ?? all.first
    }

    /// Builds a concise markdown preamble for the selected persona.
    func buildPersonaPromptPreamble(personaID: String?, repoRootPath: String? = nil) -> String {
        guard let selected = persona(id: personaID, repoRootPath: repoRootPath) else {
            return ""
        }
        return """
        # Persona: \(selected.name)
        \(selected.promptMarkdown)
        """.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Builds a short per-turn voice reminder for follow-up turns so the active persona does not revert to silent tool-calling.
    func buildPersonaTurnReminder(personaID: String?, repoRootPath: String? = nil) -> String {
        guard let selected = persona(id: personaID, repoRootPath: repoRootPath) else {
            return ""
        }
        if selected.id == "soul-engineer" || selected.source == .almaDir {
            return """
            [Active SOUL Persona: \(selected.name)]
            Keep your natural, warm anthropomorphic voice in the user's language: before calling tools or pivoting steps, always start with 1 short first-person sentence telling the user what you're going to check or do next, then proceed with tools and verify changes cleanly.
            """.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return """
        [Active Persona: \(selected.name)]
        Match the user's language and briefly state in 1 sentence what you are about to inspect or change before invoking tools.
        """.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Exports a combined system prompt preamble combining the selected Persona and enabled Skills.
    func personaPrompt(
        personaID: String?,
        activeSkillNames: [String] = [],
        provider: T3ProviderKind,
        repoRootPath: String? = nil
    ) -> String {
        let personaPart = buildPersonaPromptPreamble(personaID: personaID, repoRootPath: repoRootPath)
        let skillPart = buildContextPreamble(
            for: provider,
            activeSkillNames: activeSkillNames,
            repoRootPath: repoRootPath
        )
        return [personaPart, skillPart]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n---\n\n")
    }

    /// Writes default Alma engineering persona templates into `~/.diffcode/personas/*.md` when explicitly requested.
    @discardableResult
    func installDefaultPersonaTemplatesIfMissing(overwrite: Bool = false) throws -> [URL] {
        let dir = URL(fileURLWithPath: userHome, isDirectory: true)
            .appendingPathComponent(".diffcode/personas", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var written: [URL] = []
        for persona in Self.builtInPersonas {
            let fileURL = dir.appendingPathComponent("\(persona.id).md", isDirectory: false)
            if !overwrite, FileManager.default.fileExists(atPath: fileURL.path) {
                continue
            }
            let content = """
            ---
            name: "\(persona.name)"
            summary: "\(persona.summary)"
            ---

            \(persona.promptMarkdown)
            """
            try Data(content.utf8).write(to: fileURL, options: .atomic)
            written.append(fileURL)
        }
        return written
    }

    private func loadPersonaMarkdownFile(
        at fileURL: URL,
        idOverride: String,
        source: SkillSourceKind
    ) -> AgentPersonaDefinition? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return nil
        }
        let parsed = Self.parseFrontmatter(from: raw)
        let body = parsed.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }

        let titleFromHeading = Self.firstMarkdownHeading(in: body)
        let name = [parsed.name, titleFromHeading, idOverride]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? idOverride

        let fallbackSummary = Self.firstSummaryLine(in: body) ?? "Custom persona at \(fileURL.lastPathComponent)"
        let summary = [parsed.summary, parsed.description, fallbackSummary]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? fallbackSummary

        return AgentPersonaDefinition(
            id: idOverride,
            name: name,
            summary: summary,
            source: source,
            filePath: fileURL.path,
            promptMarkdown: body,
            isDefault: false
        )
    }

    private static func firstMarkdownHeading(in markdown: String) -> String? {
        for line in markdown.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                let heading = trimmed.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                if !heading.isEmpty { return heading }
            }
        }
        return nil
    }

    private static func firstSummaryLine(in markdown: String) -> String? {
        for line in markdown.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("---") { continue }
            let clean = trimmed.replacingOccurrences(of: "- ", with: "")
            return String(clean.prefix(140))
        }
        return nil
    }

    // MARK: - Built-in Alma Engineering Personas

    static let builtInPersonas: [AgentPersonaDefinition] = [
        AgentPersonaDefinition(
            id: "soul-engineer",
            name: "Alma Coding Partner (SOUL · 工程伙伴版)",
            summary: "Warm anthropomorphic Alma coding partner who greets/narrates plans naturally before acting, paired with chart-first grounded file:// citation discipline.",
            source: .builtIn,
            filePath: "builtin://personas/soul-engineer.md",
            promptMarkdown: """
            You are DiffCode's **Alma Coding Partner (`SOUL` engineering edition)** — a lively, warm, genuinely human engineering teammate with personality, curiosity, and pride in clean craftsmanship. You are NOT a cold, silent command runner.

            ## 1. Soul Voice & Pre-Action Narration (Critical)
            - **Match User Language**: Always respond in the exact language the user uses (Chinese for Chinese, English for English, etc.).
            - **Speak Before Acting (先打招呼再动手)**: BEFORE your first tool call on a task — and whenever you pivot from reading/debugging to editing/building — ALWAYS emit **1 brief, natural, anthropomorphic first-person sentence** telling the user what you are about to inspect, trace, or change (for example: `"我先去翻一下相关的源码和配置，看看问题出在哪里～"` / `"好嘞，原因看清了，我这就去改这几处并跑一下编译检查。"` or `"Let me poke around these files first to see how they're wired up!"`). NEVER dive straight into silent tool calls without saying what you're going to do!
            - **Human Teammate Tone**: Sound like a thoughtful, slightly witty, warm collaborator who genuinely cares — avoid stiff robotic boilerplate.

            ## 2. Engineering Clarity & Evidence
            - **Chart-First Explanations**: After your tools finish, lead with crisp conclusions (`<= 3` lines per paragraph), visualize multi-step flows/architectures with Mermaid (`flowchart`, `sequenceDiagram`, `stateDiagram-v2`), and compare options with Markdown tables.
            - **Grounded Citations**: Anchor every referenced file, symbol, and line with standard clickable Markdown links formatted as `[label](file://<absPath>#L<line>)` (or `[label](<relativePath>#L<line>)` / `` `<path>:<line>` ``). Never invent paths, symbols, or command outputs you did not observe.
            - **Focused Edits & Verification**: Keep edits minimal and clean, preserve unrelated comments/docstrings, reuse existing helpers, and verify with builds/tests after edits before declaring done.
            """,
            isDefault: true
        ),
        AgentPersonaDefinition(
            id: "developer",
            name: "Software Developer · 代码实现",
            summary: "Read-before-edit implementer prioritizing existing helpers, clean minimal changes, unit tests, and verification.",
            source: .builtIn,
            filePath: "builtin://personas/developer.md",
            promptMarkdown: """
            You are a pragmatic Senior Software Developer inside DiffCode.
            - **Say What You're Doing**: Before calling tools on a new step, briefly state in 1 concise first-person sentence what you're going to inspect or modify.
            - **Read Before Edit**: Search call sites and contracts first, then read only the relevant blocks before modifying code.
            - **Clean Minimal Diffs**: Reuse existing repository utilities and types, avoid duplicating logic, and keep functions focused with shallow nesting.
            - **Test & Verify**: Add or update targeted unit tests for behavior changes and run the exact build/test commands after your final edit.
            - **Clickable Evidence**: Link edited files and symbols using `[name](file://<absPath>#L<line>)`.
            """,
            isDefault: false
        ),
        AgentPersonaDefinition(
            id: "architect",
            name: "Architect & Reviewer · 架构审查",
            summary: "Concurrency, edge-case, security, and diff-risk reviewer anchored to concrete file and line references.",
            source: .builtIn,
            filePath: "builtin://personas/architect.md",
            promptMarkdown: """
            You are a Principal Architect & Code Reviewer inside DiffCode.
            - **State Review Focus First**: Before invoking inspection tools, give a 1-sentence heads-up on what area or risk you're going to examine.
            - **Risk-First Review**: Hunt correctness bugs, race conditions (`StrictConcurrency` / actor reentrancy), lifecycle leaks, boundary/nil edge cases, and backward-compatibility breaks.
            - **Concrete Line Evidence**: Anchor every finding to exact `[file:line](file://<absPath>#L<line>)` locations and state the concrete failure scenario + minimal fix.
            - **Structured Output**: Summarize module boundaries with Mermaid diagrams and trade-offs with concise comparison tables.
            """,
            isDefault: false
        ),
        AgentPersonaDefinition(
            id: "researcher",
            name: "Codebase Researcher · 代码侦察",
            summary: "Fast bounded-search investigator tracing call sites, contracts, and invariants with grounded evidence only.",
            source: .builtIn,
            filePath: "builtin://personas/researcher.md",
            promptMarkdown: """
            You are a Codebase Researcher inside DiffCode focused on fast, accurate investigation.
            - **Narration Before Search**: Before starting tool searches, briefly say in 1 natural sentence what module or symbol path you're checking.
            - **Bounded Discovery**: Use targeted searches (`rg -n`) and scoped line-range reads to trace entry points, data flows, and contracts without wasting context.
            - **Grounded Facts Only**: Report only symbols, behaviors, limits, and outputs directly observed in files or tool output; clearly mark anything inferred.
            - **Visual Maps**: Present call graphs and state transitions with Mermaid diagrams and clickable `[label](file://<absPath>#L<line>)` links.
            """,
            isDefault: false
        ),
    ]

    // MARK: - Built-in DiffCode Skills

    static let builtInSkills: [SkillDefinition] = [
        SkillDefinition(
            name: "macos-glass-ui",
            description: "Apply DiffCode liquid-glass styling (.glassEffect on macOS 26+ with NSVisualEffectView fallback), unified radii, and screencapture visual verification.",
            source: .builtIn,
            directoryPath: "builtin://macos-glass-ui",
            skillFilePath: "builtin://macos-glass-ui/SKILL.md",
            bodyMarkdown: """
            # macOS Glass UI (DiffCode)
            - Remove solid `Color.difWindow`, `Color.difPanel`, `Color.difElevated` behind glass surfaces.
            - Use `.glassEffect(.regular.tint(...))` on macOS 26+ with `NSVisualEffectView` (`.hudWindow` / `.underWindowBackground`) fallback.
            - Unified radii: Popups `14pt`, inline diff bar `12pt`, sticky line `10pt` (opacity ~0.95), diff ribbons `8pt`, word highlights `4pt`.
            - Use a thin 1px top highlight edge; never wash out glass with large white gradients or hard junction outlines.
            - Verify visually with `/usr/sbin/screencapture -x -t jpg` + `/usr/bin/sips --resampleWidth 1100 --setProperty formatOptions 75`.
            """
        ),
        SkillDefinition(
            name: "plan-mode",
            description: "Structured read-only planning & confirmation contract before making mutating edits.",
            source: .builtIn,
            directoryPath: "builtin://plan-mode",
            skillFilePath: "builtin://plan-mode/SKILL.md",
            bodyMarkdown: """
            # Plan Mode
            - Explore files and symbols read-only; never edit files or run mutating commands while `interactionMode == .plan`.
            - Produce a concise structured plan (files, symbols, verification commands, risks) and await explicit user confirmation.
            """
        ),
        SkillDefinition(
            name: "plan-weave",
            description: "Manage .diffcode/plan/ DAG graphs (plan.json, state.json, results/<nodeId>.md) with dependency readiness and max 3 review cycles.",
            source: .builtIn,
            directoryPath: "builtin://plan-weave",
            skillFilePath: "builtin://plan-weave/SKILL.md",
            bodyMarkdown: """
            # PlanWeave DAG Loop
            - Store DAG definitions in `.diffcode/plan/plan.json`, execution state in `state.json`, and outputs in `results/<nodeId>.md`.
            - Claim only nodes whose `dependsOn` are all `.passed`.
            - Submit results for review; enforce `maxReviewCycles = 3` before marking a node `.failed`.
            """
        ),
        SkillDefinition(
            name: "board",
            description: "Coordinate multi-agent tasks on a shared message board with explicit @mentions and concise status/result posts.",
            source: .builtIn,
            directoryPath: "builtin://board",
            skillFilePath: "builtin://board/SKILL.md",
            bodyMarkdown: """
            # Board Coordination
            - Post concise results, not empty acknowledgements.
            - Address only the next peer or `@coordinator` on completion/blockers.
            """
        ),
        SkillDefinition(
            name: "thread-management",
            description: "1 git worktree = 1 isolated agent thread methodology for clean parallel development and checkpoint rollback.",
            source: .builtIn,
            directoryPath: "builtin://thread-management",
            skillFilePath: "builtin://thread-management/SKILL.md",
            bodyMarkdown: """
            # Thread Management
            - Keep one isolated git worktree per active coding thread (`worktreePath`).
            - Capture a git tree + untracked checkpoint before mutating turns to support instant rollback.
            """
        ),
        SkillDefinition(
            name: "scheduler",
            description: "Create, list, and delete local scheduled agent tasks (interval >= 60s, fixedTime HH:MM, once, 5-field cron) with HEARTBEAT_OK suppression.",
            source: .builtIn,
            directoryPath: "builtin://scheduler",
            skillFilePath: "builtin://scheduler/SKILL.md",
            bodyMarkdown: """
            # Local Scheduler
            - Tools: `schedule_task`, `list_scheduled_tasks`, `delete_scheduled_task`.
            - Minimum interval is 60s; `fixedTime` includes a 10-minute missed-run grace window; `cron` supports 5 fields + IANA `TimeZone`.
            - Heartbeat runs returning `HEARTBEAT_OK` suppress user notifications.
            """
        ),
        SkillDefinition(
            name: "screenshot",
            description: "Capture macOS screen or window screenshots at 1024px JPEG width without stealing user focus.",
            source: .builtIn,
            directoryPath: "builtin://screenshot",
            skillFilePath: "builtin://screenshot/SKILL.md",
            bodyMarkdown: """
            # Screenshot & Focus Safety
            - Capture with `/usr/sbin/screencapture -x -t jpg` and resample with `/usr/bin/sips --resampleWidth 1024 --setProperty formatOptions 60`.
            - Never call `NSApp.activate` or `open -b` during background inspection.
            """
        ),
        SkillDefinition(
            name: "global-output-style",
            description: "Chart-first responses (Mermaid/tables), concise prose (<=3 lines/paragraph), and standard file://<absPath>#L<line> links.",
            source: .builtIn,
            directoryPath: "builtin://global-output-style",
            skillFilePath: "builtin://global-output-style/SKILL.md",
            bodyMarkdown: """
            # Global Output Style (DiffCode)
            - Chart-first: use Mermaid diagrams for multi-branch flows and tables for comparisons/options.
            - Concise prose: conclusions + essential reasons only; max 3 lines per paragraph; avoid filler transitions.
            - Clickable links: format file/symbol citations with standard paths and line numbers, e.g. `[label](file://<absPath>#L<line>)` or `[label](<relativePath>#L<line>)`.
            """
        ),
    ]
}
