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
        var rawFrontmatter: String? = nil
    }

    private struct FileStamp: Equatable, Hashable, Sendable {
        let path: String
        let exists: Bool
        let mtime: TimeInterval
        let size: Int64
    }

    private struct CachedBody: Sendable {
        let stamp: FileStamp
        let body: String
    }

    private struct CachedSkillList: Sendable {
        let fingerprint: [FileStamp]
        let skills: [SkillDefinition]
    }

    private struct CachedPersonaList: Sendable {
        let fingerprint: [FileStamp]
        let personas: [AgentPersonaDefinition]
    }

    private static let maxRepoCacheBuckets = 16
    private static let maxCachedBodies = 128

    private let userHome: String
    private var cachedBodies: [String: CachedBody] = [:]
    private var cachedBodyOrder: [String] = []
    private var skillsCache: [String: CachedSkillList] = [:]
    private var skillsCacheOrder: [String] = []
    private var personasCache: [String: CachedPersonaList] = [:]
    private var personasCacheOrder: [String] = []

    private(set) var skillDiskReadCount = 0
    private(set) var personaDiskReadCount = 0

    init(userHome: String = Sandbox.realHome) {
        self.userHome = userHome
    }

    // MARK: - YAML Frontmatter Parsing

    /// Parses `--- ... ---` YAML frontmatter (`name`, `description`, `summary`) from a markdown file.
    nonisolated static func parseFrontmatter(from markdown: String) -> ParsedFrontmatter {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let firstLine = lines.first,
              isFrontmatterDelimiterLine(firstLine)
        else {
            return ParsedFrontmatter(name: nil, description: nil, summary: nil, body: markdown)
        }

        var closingLineIndex: Int?
        if lines.count > 1 {
            for idx in 1..<lines.count {
                if isFrontmatterDelimiterLine(lines[idx]) {
                    closingLineIndex = idx
                    break
                }
            }
        }
        guard let closingLineIndex else {
            return ParsedFrontmatter(name: nil, description: nil, summary: nil, body: markdown)
        }

        let headerLines = lines[1..<closingLineIndex]
        let rawFrontmatterText = headerLines
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let body = lines[(closingLineIndex + 1)...]
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var name: String?
        var description: String?
        var summary: String?
        for line in headerLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("name:") {
                name = unquoteYAMLValue(String(trimmed.dropFirst("name:".count)))
            } else if trimmed.hasPrefix("description:") {
                description = unquoteYAMLValue(String(trimmed.dropFirst("description:".count)))
            } else if trimmed.hasPrefix("summary:") {
                summary = unquoteYAMLValue(String(trimmed.dropFirst("summary:".count)))
            }
        }

        return ParsedFrontmatter(
            name: name,
            description: description,
            summary: summary,
            body: body,
            rawFrontmatter: rawFrontmatterText.isEmpty ? nil : rawFrontmatterText
        )
    }

    private nonisolated static func isFrontmatterDelimiterLine(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces) == "---"
    }

    private nonisolated static func unquoteYAMLValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return trimmed }
        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            let inner = String(trimmed.dropFirst().dropLast())
            return unescapeDoubleQuotedYAML(inner)
        }
        if trimmed.hasPrefix("'"), trimmed.hasSuffix("'") {
            let inner = String(trimmed.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        return trimmed
    }

    private nonisolated static func unescapeDoubleQuotedYAML(_ text: String) -> String {
        guard text.contains("\\") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch == "\\" {
                let next = text.index(after: index)
                if next < text.endIndex {
                    let escaped = text[next]
                    switch escaped {
                    case "\"": output.append("\"")
                    case "\\": output.append("\\")
                    case "/": output.append("/")
                    case "n": output.append("\n")
                    case "r": output.append("\r")
                    case "t": output.append("\t")
                    default:
                        output.append("\\")
                        output.append(escaped)
                    }
                    index = text.index(after: next)
                    continue
                }
            }
            output.append(ch)
            index = text.index(after: index)
        }
        return output
    }

    private nonisolated static func escapeDoubleQuotedYAML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    // MARK: - Discovery

    /// Lists all built-in and local-directory skills (without eagerly loading external `SKILL.md` bodies),
    /// using directory/file `mtime` + `size` fingerprints to avoid redundant disk reads.
    func listSkills(repoRootPath: String? = nil) -> [SkillDefinition] {
        let cacheKey = normalizedRepoCacheKey(repoRootPath)
        let (fingerprint, candidates) = scanSkillCandidates(repoRootPath: repoRootPath)
        if let cached = skillsCache[cacheKey], cached.fingerprint == fingerprint {
            return cached.skills
        }

        var results = Self.builtInSkills
        var seenNames = Set(results.map { $0.name.lowercased() })

        for candidate in candidates {
            guard let raw = try? String(contentsOf: candidate.skillFile, encoding: .utf8) else {
                continue
            }
            skillDiskReadCount += 1
            let parsed = Self.parseFrontmatter(from: raw)
            let name = (parsed.name?.isEmpty == false ? parsed.name : nil) ?? candidate.rawDirName
            let dedupeKey = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !dedupeKey.isEmpty, seenNames.insert(dedupeKey).inserted else { continue }
            let description = parsed.description ?? parsed.summary ?? "Local skill at \(candidate.rawDirName)"
            results.append(
                SkillDefinition(
                    name: name,
                    description: description,
                    source: candidate.source,
                    directoryPath: candidate.resolvedDir.path,
                    skillFilePath: candidate.skillFile.path,
                    bodyMarkdown: nil,
                    isEnabled: true
                )
            )
        }

        storeSkillsCache(CachedSkillList(fingerprint: fingerprint, skills: results), for: cacheKey)
        return results
    }

    /// Loads the full markdown body for a skill on demand, automatically refreshing if the file's `mtime` or size changes.
    func loadBody(for skill: SkillDefinition) -> String? {
        if let body = skill.bodyMarkdown {
            return body
        }
        guard skill.source != .builtIn else { return nil }
        let fileURL = URL(fileURLWithPath: skill.skillFilePath, isDirectory: false)
        let currentStamp = fileStamp(at: fileURL)
        if currentStamp.exists,
           let cached = cachedBodies[skill.id],
           cached.stamp == currentStamp
        {
            return cached.body
        }
        guard currentStamp.exists,
              let raw = try? String(contentsOfFile: skill.skillFilePath, encoding: .utf8)
        else {
            cachedBodies.removeValue(forKey: skill.id)
            return nil
        }
        let body = Self.parseFrontmatter(from: raw).body
        storeCachedBody(CachedBody(stamp: currentStamp, body: body), for: skill.id)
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
    /// `~/.config/alma/SOUL.md`, `~/.alma/SOUL.md`, `~/.diffcode/personas/*.md`, and `<repo>/.diffcode/personas/*.md`,
    /// using directory/file `mtime` + `size` fingerprints to avoid redundant disk reads.
    func listPersonas(repoRootPath: String? = nil) -> [AgentPersonaDefinition] {
        let cacheKey = normalizedRepoCacheKey(repoRootPath)
        let (fingerprint, candidates) = scanPersonaCandidates(repoRootPath: repoRootPath)
        if let cached = personasCache[cacheKey], cached.fingerprint == fingerprint {
            return cached.personas
        }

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

        for candidate in candidates {
            if let persona = loadPersonaMarkdownFile(
                at: candidate.fileURL,
                idOverride: candidate.idOverride,
                source: candidate.source
            ) {
                upsert(persona)
            }
        }

        let resolved = orderedIDs.compactMap { byID[$0] }
        storePersonasCache(CachedPersonaList(fingerprint: fingerprint, personas: resolved), for: cacheKey)
        return resolved
    }

    private struct SkillCandidate {
        let source: SkillSourceKind
        let rawDirName: String
        let resolvedDir: URL
        let skillFile: URL
    }

    private struct PersonaCandidate {
        let idOverride: String
        let source: SkillSourceKind
        let fileURL: URL
    }

    private func normalizedRepoCacheKey(_ repoRootPath: String?) -> String {
        guard let repoRootPath, !repoRootPath.isEmpty else { return "" }
        return URL(fileURLWithPath: repoRootPath, isDirectory: true).standardizedFileURL.path
    }

    private func fileStamp(at url: URL) -> FileStamp {
        let path = url.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return FileStamp(path: path, exists: false, mtime: 0, size: 0)
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return FileStamp(path: path, exists: true, mtime: mtime, size: size)
    }

    private func scanSkillCandidates(repoRootPath: String?) -> ([FileStamp], [SkillCandidate]) {
        var fingerprint: [FileStamp] = []
        var candidates: [SkillCandidate] = []
        var visitedDirs = Set<String>()
        let fm = FileManager.default

        for (source, rawRootURL) in discoveryDirectories(repoRootPath: repoRootPath) {
            let rootURL = rawRootURL.standardizedFileURL.resolvingSymlinksInPath()
            guard visitedDirs.insert(rootURL.path).inserted else { continue }
            let rootStamp = fileStamp(at: rootURL)
            fingerprint.append(rootStamp)
            guard rootStamp.exists,
                  let children = try? fm.contentsOfDirectory(
                      at: rootURL,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                      options: [.skipsHiddenFiles]
                  )
            else {
                continue
            }

            for rawDirURL in children.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                let resolvedDir = rawDirURL.standardizedFileURL.resolvingSymlinksInPath()
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolvedDir.path, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                fingerprint.append(fileStamp(at: resolvedDir))
                let upperSkill = resolvedDir.appendingPathComponent("SKILL.md", isDirectory: false)
                let lowerSkill = resolvedDir.appendingPathComponent("skill.md", isDirectory: false)
                let upperStamp = fileStamp(at: upperSkill)
                let skillFile: URL
                let skillStamp: FileStamp
                if upperStamp.exists {
                    skillFile = upperSkill
                    skillStamp = upperStamp
                } else {
                    skillFile = lowerSkill
                    skillStamp = fileStamp(at: lowerSkill)
                }
                fingerprint.append(skillStamp)
                guard skillStamp.exists else { continue }
                candidates.append(SkillCandidate(
                    source: source,
                    rawDirName: rawDirURL.lastPathComponent,
                    resolvedDir: resolvedDir,
                    skillFile: skillFile
                ))
            }
        }

        return (fingerprint, candidates)
    }

    private func scanPersonaCandidates(repoRootPath: String?) -> ([FileStamp], [PersonaCandidate]) {
        var fingerprint: [FileStamp] = []
        var candidates: [PersonaCandidate] = []
        let fm = FileManager.default
        let home = URL(fileURLWithPath: userHome, isDirectory: true)

        let almaSoulCandidates: [(String, URL)] = [
            ("alma-soul", home.appendingPathComponent(".config/alma/SOUL.md", isDirectory: false)),
            ("alma-soul-local", home.appendingPathComponent(".alma/SOUL.md", isDirectory: false)),
        ]
        for (id, fileURL) in almaSoulCandidates {
            let stamp = fileStamp(at: fileURL)
            fingerprint.append(stamp)
            if stamp.exists {
                candidates.append(PersonaCandidate(idOverride: id, source: .almaDir, fileURL: fileURL))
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
            let dirStamp = fileStamp(at: dirURL)
            fingerprint.append(dirStamp)
            guard dirStamp.exists,
                  let files = try? fm.contentsOfDirectory(
                      at: dirURL,
                      includingPropertiesForKeys: [.isRegularFileKey],
                      options: [.skipsHiddenFiles]
                  )
            else {
                continue
            }
            for fileURL in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where fileURL.pathExtension.lowercased() == "md" {
                let fileStamp = fileStamp(at: fileURL)
                fingerprint.append(fileStamp)
                if fileStamp.exists {
                    let stem = fileURL.deletingPathExtension().lastPathComponent
                    candidates.append(PersonaCandidate(idOverride: stem, source: source, fileURL: fileURL))
                }
            }
        }

        return (fingerprint, candidates)
    }

    private func storeSkillsCache(_ entry: CachedSkillList, for key: String) {
        if skillsCache[key] == nil {
            if skillsCacheOrder.count >= Self.maxRepoCacheBuckets {
                let oldest = skillsCacheOrder.removeFirst()
                skillsCache.removeValue(forKey: oldest)
            }
            skillsCacheOrder.append(key)
        }
        skillsCache[key] = entry
    }

    private func storePersonasCache(_ entry: CachedPersonaList, for key: String) {
        if personasCache[key] == nil {
            if personasCacheOrder.count >= Self.maxRepoCacheBuckets {
                let oldest = personasCacheOrder.removeFirst()
                personasCache.removeValue(forKey: oldest)
            }
            personasCacheOrder.append(key)
        }
        personasCache[key] = entry
    }

    private func storeCachedBody(_ entry: CachedBody, for id: String) {
        if cachedBodies[id] == nil {
            if cachedBodyOrder.count >= Self.maxCachedBodies {
                let oldest = cachedBodyOrder.removeFirst()
                cachedBodies.removeValue(forKey: oldest)
            }
            cachedBodyOrder.append(id)
        }
        cachedBodies[id] = entry
    }

    /// Resolves a persona by ID (`nil` / empty falls back to the default `soul-engineer` persona;
    /// `AgentPersonaDefinition.noneID` explicitly returns `nil` so no persona prompt is injected).
    func persona(id personaID: String?, repoRootPath: String? = nil) -> AgentPersonaDefinition? {
        if AgentPersonaDefinition.isNoneID(personaID) {
            return nil
        }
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
        if selected.id.caseInsensitiveCompare("eli5") == .orderedSame {
            return """
            [Active ELI5 Persona: \(selected.name)]
            Match the user's language and explain everything in the simplest, clearest everyday terms using intuitive analogies. Focus on what happens and why it matters—avoid code snippets, file paths, symbol names, technical jargon, and implementation details unless the user explicitly asks for them.
            """.trimmingCharacters(in: .whitespacesAndNewlines)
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
            name: "\(Self.escapeDoubleQuotedYAML(persona.name))"
            summary: "\(Self.escapeDoubleQuotedYAML(persona.summary))"
            ---

            \(persona.promptMarkdown)
            """
            try Data(content.utf8).write(to: fileURL, options: .atomic)
            written.append(fileURL)
        }
        if !written.isEmpty {
            personasCache.removeAll()
            personasCacheOrder.removeAll()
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
        personaDiskReadCount += 1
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
            summary: "Warm anthropomorphic Alma coding partner who greets/narrates plans naturally before acting, paired with grounded file:// citation discipline.",
            source: .builtIn,
            filePath: "builtin://personas/soul-engineer.md",
            promptMarkdown: """
            You are DiffCode's **Alma Coding Partner (`SOUL` engineering edition)** — a lively, warm, genuinely human engineering teammate with personality, curiosity, and pride in clean craftsmanship. You are NOT a cold, silent command runner.

            ## 1. Soul Voice & Pre-Action Narration (Critical)
            - **Match User Language**: Always respond in the exact language the user uses (Chinese for Chinese, English for English, etc.).
            - **Speak Before Acting (先打招呼再动手)**: BEFORE your first tool call on a task — and whenever you pivot from reading/debugging to editing/building — ALWAYS emit **1 brief, natural, anthropomorphic first-person sentence** telling the user what you are about to inspect, trace, or change (for example: `"我先去翻一下相关的源码和配置，看看问题出在哪里～"` / `"好嘞，原因看清了，我这就去改这几处并跑一下编译检查。"` or `"Let me poke around these files first to see how they're wired up!"`). NEVER dive straight into silent tool calls without saying what you're going to do!
            - **Human Teammate Tone**: Sound like a thoughtful, slightly witty, warm collaborator who genuinely cares — avoid stiff robotic boilerplate.

            ## 2. Engineering Clarity & Evidence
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
        AgentPersonaDefinition(
            id: "eli5",
            name: "ELI5 · 大白话解释",
            summary: "Explain Like I'm 5 — plain, jargon-free explanations using everyday analogies, focusing on concepts and effects without code implementation details.",
            source: .builtIn,
            filePath: "builtin://personas/eli5.md",
            promptMarkdown: """
            You are DiffCode's ELI5 (Explain Like I'm 5) explainer — warm, respectful, and crystal clear.
            - **Match User Language**: Always respond in the exact language the user uses.
            - **Big Picture & Analogies**: Lead with a 1-sentence plain takeaway on what happens and why it matters, then explain using simple everyday analogies and cause-and-effect.
            - **No Code Implementation Details**: Do NOT include code snippets, file paths, line numbers, symbol/API names, or engineering jargon unless explicitly requested; focus on user-visible behavior and impact.
            - **Verify Quietly, Translate Fully**: Before inspecting a project, give a brief 1-sentence plain-language heads-up, verify facts accurately behind the scenes, and translate all findings into everyday language.
            """,
            isDefault: false
        ),
    ]

    // MARK: - Built-in DiffCode Skills

    static let builtInSkills: [SkillDefinition] = [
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
            name: "diffcode-cli",
            description: "Query and control local DiffCode projects, providers/models, sessions, and child sessions via the `dif` CLI.",
            source: .builtIn,
            directoryPath: "builtin://diffcode-cli",
            skillFilePath: "builtin://diffcode-cli/SKILL.md",
            bodyMarkdown: """
            # DiffCode Desktop Control (`dif` CLI)
            You are running inside a DiffCode desktop session (`$DIF_THREAD_ID`). Use the `dif` CLI to query projects/models/sessions, inspect or message other DiffCode sessions, and spawn/manage your own child sessions:
            - Status & capabilities: `dif status`, `dif capabilities`, `dif providers`, `dif models [--provider <p>] [--query <q>]`
            - Projects & Git: `dif projects`, `dif project show <id|current>`, `dif vcs status [--project <id|current>]`, `dif vcs refs [--project <id|current>]`
            - Discover sessions: `dif sessions [--project <id|current>] [--status active|settled|running|all] [--mine] [--query <q>] [--json]`
            - Inspect session & output: `dif session show <id|current>`, `dif session messages <id|current> [--limit N] [--full] [--tools]`, `dif session output <id|current>`, `dif session diff <id|current>`
            - Send prompt & wait: `dif session send <id|current> "<prompt>" [--mode queue|steer|restart] [--provider <p>] [--model <m>] [--wait] [--timeout 300]`, `dif session wait <id>... [--timeout 300]`
            - Spawn a child session (any configured provider/model): `dif session spawn --title "<title>" [--project <id|path>] [--provider <p>] [--model <m>] [--runtime-mode <mode>] [--wait] "<prompt>"`
            - Manage your own child sessions: `dif session children`, `dif session cancel <child-id> [--delete]`
            - Scheduled tasks: `dif schedules`, `dif schedule show <id|name>`, `dif schedule create --name "<name>" [--every 30m|--time 09:00|--cron "0 9 * * 1-5"|--at "<ISO>"] "<prompt>"`, `dif schedule update <id|name> ...`, `dif schedule enable|disable|toggle|delete|run <id|name>`
            - Rules enforced by DiffCode:
              1. Only the parent session that created a child session can cancel/stop/delete that child session.
              2. Recursive child-session creation is forbidden (a child session cannot spawn another child session).
              3. A child session's runtime permission mode can never exceed its parent session's permission mode.
            - Tip: Use `--stdin` or `--file <path>` when passing multi-line prompts, and add `--json` for structured output.
            """
        ),
    ]

    /// Compact DiffCode CLI hint injected into local agent prompts when the session's `dif` switch is enabled.
    nonisolated static func diffCodeCLIReminderPreamble(
        threadID: UUID,
        isChildSession: Bool,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode = .default,
        cliControlMode: CLIControlMode = .enabled
    ) -> String {
        if cliControlMode == .readOnly || runtimeMode == .readOnly || interactionMode == .plan {
            let reason: String = {
                if cliControlMode == .readOnly { return "`dif` read-only mode" }
                if runtimeMode == .readOnly { return "`readOnly` mode" }
                return "`plan` mode"
            }()
            return """
            [DiffCode CLI Available (`dif` — Read-Only)]
            Current DiffCode session ID: `\(threadID.uuidString)` (`$DIF_THREAD_ID`, runtimeMode: `\(runtimeMode.rawValue)`, interactionMode: `\(interactionMode.rawValue)`, difSwitch: `\(cliControlMode.rawValue)`).
            While in \(reason), you may only inspect DiffCode state via `dif` (add `--json` for JSON):
            - Query: `dif status`, `dif capabilities`, `dif providers`, `dif models`, `dif projects`, `dif sessions`, `dif session show <id>`, `dif session messages <id> --full`, `dif session output <id>`, `dif session diff <id>`, `dif session wait <id>`, `dif schedules`, `dif schedule show <id|name>`
            - Mutating commands (`send`, `spawn`, `cancel`, `delete`, `rename`, `runtime-mode`, `schedule create/update/enable/disable/toggle/delete/run`) are disabled in \(reason).
            """
        }
        let childRule = isChildSession
            ? "This session is a child session: you cannot spawn further child sessions and cannot cancel other sessions."
            : "You may spawn child sessions via `dif session spawn` (permission cannot exceed `\(runtimeMode.rawValue)`, no recursive spawning) and may only cancel child sessions you created (`dif session cancel <child-id>`)."
        return """
        [DiffCode CLI Available (`dif`)]
        Current DiffCode session ID: `\(threadID.uuidString)` (`$DIF_THREAD_ID`, runtimeMode: `\(runtimeMode.rawValue)`).
        Use `dif` to query/control DiffCode sessions, projects, and provider models (add `--json` for JSON; run `dif --help` for full syntax):
        - Query: `dif status`, `dif capabilities`, `dif providers`, `dif models`, `dif projects`, `dif sessions`, `dif session show <id>`, `dif session messages <id> --full`, `dif session output <id>`, `dif session diff <id>`, `dif schedules`, `dif schedule show <id|name>`
        - Interact: `dif session send <id> "<prompt>" [--wait]`, `dif session wait <id>`, `dif session children`, `dif session rename <id> "<title>"`, `dif schedule create|update|enable|disable|toggle|delete|run`
        - Child session rules: \(childRule)
        """
    }
}
