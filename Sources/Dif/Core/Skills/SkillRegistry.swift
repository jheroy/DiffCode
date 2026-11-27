import Foundation

/// Scans local skill directories, embeds built-in DiffCode skills, and builds provider context preambles.
actor SkillRegistry {
    static let shared = SkillRegistry()

    struct ParsedFrontmatter: Equatable, Sendable {
        var name: String?
        var description: String?
        var body: String
    }

    private var cachedBodies: [String: String] = [:]

    init() {}

    // MARK: - YAML Frontmatter Parsing

    /// Parses `--- ... ---` YAML frontmatter (`name`, `description`) from a `SKILL.md` file.
    static func parseFrontmatter(from markdown: String) -> ParsedFrontmatter {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") else {
            return ParsedFrontmatter(name: nil, description: nil, body: markdown)
        }
        let afterOpening = normalized.dropFirst(4)
        guard let closingRange = afterOpening.range(of: "\n---\n") ?? afterOpening.range(of: "\n---") else {
            return ParsedFrontmatter(name: nil, description: nil, body: markdown)
        }

        let headerBlock = String(afterOpening[..<closingRange.lowerBound])
        let bodyStart = closingRange.upperBound
        let body = String(afterOpening[bodyStart...]).trimmingCharacters(in: .whitespacesAndNewlines)

        var name: String?
        var description: String?
        for line in headerBlock.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("name:") {
                name = unquoteYAMLValue(String(trimmed.dropFirst("name:".count)))
            } else if trimmed.hasPrefix("description:") {
                description = unquoteYAMLValue(String(trimmed.dropFirst("description:".count)))
            }
        }

        return ParsedFrontmatter(name: name, description: description, body: body)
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

        for (source, rootURL) in discoveryDirectories(repoRootPath: repoRootPath) {
            guard FileManager.default.fileExists(atPath: rootURL.path) else { continue }
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for dirURL in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let skillFile = dirURL.appendingPathComponent("SKILL.md", isDirectory: false)
                guard FileManager.default.fileExists(atPath: skillFile.path),
                      let raw = try? String(contentsOf: skillFile, encoding: .utf8)
                else {
                    continue
                }
                let parsed = Self.parseFrontmatter(from: raw)
                let name = (parsed.name?.isEmpty == false ? parsed.name : nil) ?? dirURL.lastPathComponent
                let description = parsed.description ?? "Local skill at \(dirURL.lastPathComponent)"
                results.append(
                    SkillDefinition(
                        name: name,
                        description: description,
                        source: source,
                        directoryPath: dirURL.path,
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
        let home = URL(fileURLWithPath: Sandbox.realHome, isDirectory: true)
        var dirs: [(SkillSourceKind, URL)] = [
            (.agentsDir, home.appendingPathComponent(".agents/skills", isDirectory: true)),
            (.claudeDir, home.appendingPathComponent(".claude/skills", isDirectory: true)),
            (.geminiDir, home.appendingPathComponent(".gemini/config/skills", isDirectory: true)),
            (.almaDir, home.appendingPathComponent(".config/alma/skills", isDirectory: true)),
        ]
        if let repoRootPath, !repoRootPath.isEmpty {
            let repo = URL(fileURLWithPath: repoRootPath, isDirectory: true)
            dirs.append((.workspaceLocal, repo.appendingPathComponent(".diffcode/skills", isDirectory: true)))
            dirs.append((.workspaceLocal, repo.appendingPathComponent(".agents/skills", isDirectory: true)))
        }
        return dirs
    }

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
            description: "Chart-first responses (Mermaid/tables), concise prose (<=3 lines/paragraph), and clickable diffcode://open?path=...&line=...&mode=file|diff links.",
            source: .builtIn,
            directoryPath: "builtin://global-output-style",
            skillFilePath: "builtin://global-output-style/SKILL.md",
            bodyMarkdown: """
            # Global Output Style (DiffCode)
            - Chart-first: use Mermaid diagrams for multi-branch flows and tables for comparisons/options.
            - Concise prose: conclusions + essential reasons only; max 3 lines per paragraph; avoid filler transitions.
            - Clickable links: format file/symbol citations as `[label](diffcode://open?path=<absPath>&line=<line>&mode=file)` (or `mode=diff`).
            """
        ),
    ]
}
