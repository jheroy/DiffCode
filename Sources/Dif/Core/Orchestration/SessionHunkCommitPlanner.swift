import CryptoKit
import Foundation

/// Plans hunk-level scoped commits for a single Agent thread so that changes made by other sessions
/// or manual edits in the same file stay safely untouched in the working tree.
///
/// Strategy (two-layer attribution):
/// 1. **Per-turn snapshot delta extraction + 3-way merge**: Replays each turn's `(fromTreeOID -> toTreeOID)`
///    change onto `HEAD` using read-only `git merge-file -p` (never modifying the working tree or index).
/// 2. **Concurrent secondary attribution**: Whenever another peer thread overlapped in time with a turn and
///    touched the same file, extracts structured edit fingerprints from both sessions' edit tool calls (`edit`,
///    `multiedit`, `replace_file_content`, `apply_patch`, `write`, etc.) to keep only hunks belonging to
///    this thread and strip concurrent peer hunks before replaying.
/// 3. **Safe working-tree hunk projection**: Maps the resulting session-only target back onto `HEAD -> WT`
///    hunks to produce `excluded: Set<ChangeLine>` compatible with `WorkingTree.commit(whole:partial:)` and
///    `AICommitGenerator.collectCheckedDiff(excludedLines:)`, flagging overlapping or ambiguous edits as
///    conflicts rather than silently committing another session's work.
enum SessionHunkCommitPlanner {
    enum ConflictReason: Equatable, Sendable {
        /// This session and another session/external edit modified overlapping lines in the same hunk,
        /// or another session renamed/deleted a file this session touched.
        case overlappingEdit
        /// Concurrent overlapping sessions touched this file via opaque tools (e.g. shell commands)
        /// so hunks cannot be attributed automatically with confidence.
        case ambiguousConcurrentEdit
        /// Binary or UTF-16 file contains external changes mixed with this session's changes and cannot be split.
        case nonTextPartialUnsupported

        var localizedDescription: String {
            switch self {
            case .overlappingEdit:
                return L("Overlapping edits in the same region", "与其它改动在同一区域重叠")
            case .ambiguousConcurrentEdit:
                return L("Concurrent sessions edited this file via opaque commands", "并发会话通过命令修改了同一文件，无法自动区分归属")
            case .nonTextPartialUnsupported:
                return L("Binary or UTF-16 file cannot be partially split", "二进制或 UTF-16 文件无法按块拆分提交")
            }
        }
    }

    struct FileConflict: Identifiable, Equatable, Sendable {
        var path: String
        var reason: ConflictReason
        var id: String { path }
    }

    enum FileCommitMode: Equatable, Sendable {
        case whole
        case partial(includedHunks: Int, totalHunks: Int)
    }

    struct FilePlan: Identifiable, Equatable, Sendable {
        var path: String
        var mode: FileCommitMode
        var excludedLineCount: Int
        var id: String { path }

        var isPartial: Bool {
            if case .partial = mode { return true }
            return false
        }

        var shortBadgeText: String? {
            switch mode {
            case .whole:
                return nil
            case .partial(let included, let total):
                if total > 0 {
                    return L("\(included)/\(total) hunks", "仅 \(included)/\(total) 块")
                }
                return L("Partial", "部分提交")
            }
        }

        var detailedHelpText: String {
            switch mode {
            case .whole:
                return L("All uncommitted changes in this file belong to this session.",
                         "此文件的所有未提交改动均属于本会话。")
            case .partial(let included, let total):
                if total > 0 {
                    return L(
                        "Only this session's \(included) of \(total) changed hunk(s) will be committed; other changes remain in the working tree.",
                        "仅提交本会话的 \(included)/\(total) 处变更块，同文件中的其他修改将保留在工作区。"
                    )
                }
                return L(
                    "Only this session's changed lines will be committed; other changes remain in the working tree.",
                    "仅提交本会话修改的行，同文件中的其他修改将保留在工作区。"
                )
            }
        }
    }

    /// Lightweight per-file status displayed in the "Changed Files" popover and inspector before committing.
    enum FilePreviewStatus: Equatable, Sendable {
        case partial(includedHunks: Int, totalHunks: Int)
        case conflict(ConflictReason)
        case skipped

        var badgeText: String {
            switch self {
            case .partial(let included, let total):
                return total > 0 ? L("\(included)/\(total) hunks", "仅 \(included)/\(total) 块") : L("Partial", "部分")
            case .conflict:
                return L("Overlap", "有重叠")
            case .skipped:
                return L("No changes", "已无改动")
            }
        }

        var helpText: String {
            switch self {
            case .partial(let included, let total):
                if total > 0 {
                    return L(
                        "This file also has edits from another session or local work. Committing here will only include this session's \(included) of \(total) hunk(s).",
                        "此文件还包含其他会话或本地改动。在这里提交时，只会提交本会话的 \(included)/\(total) 处变更块。"
                    )
                }
                return L(
                    "This file also has edits from another session or local work. Committing here will only include this session's lines.",
                    "此文件还包含其他会话或本地改动。在这里提交时，只会提交本会话改动的行。"
                )
            case .conflict(let reason):
                return reason.localizedDescription
            case .skipped:
                return L("This session's edits are no longer present in the working tree.",
                         "本会话对此文件的改动已不在当前工作区未提交变更中。")
            }
        }
    }

    /// Explicit presence/content digest so missing (deleted) files remain distinct keys in `WorkingTreeFingerprint`
    /// instead of being silently removed by Swift's `[String: Data?]` nil-assignment semantics.
    enum FileDigest: Equatable, Sendable {
        case missing
        case present(Data)
    }

    /// Explicit staged-payload digest distinguishing deleted files from 0-byte empty regular files.
    enum StagedPayloadDigest: Equatable, Sendable {
        case deleted
        case content(Data)
    }

    /// Snapshot fingerprint of HEAD + on-disk file bytes used to detect concurrent modifications
    /// while waiting for an AI model to generate a commit message or while the user edits a draft.
    struct WorkingTreeFingerprint: Equatable, Sendable {
        var headOID: String?
        var fileDigestsByPath: [String: FileDigest]
    }

    struct Plan: Sendable {
        var repoURL: URL
        var isInitial: Bool
        var whole: [FileChange]
        var partial: [WorkingTree.PartialFile]
        var skippedPaths: [String]
        var conflicts: [FileConflict]
        var filePlans: [FilePlan]

        var commitChanges: [FileChange] {
            whole + partial.map(\.change)
        }

        var excludedLinesByPath: [String: Set<ChangeLine>] {
            var dict: [String: Set<ChangeLine>] = [:]
            for item in partial where !item.excluded.isEmpty {
                dict[item.change.path] = item.excluded
            }
            return dict
        }

        var partialPaths: Set<String> {
            Set(partial.map { $0.change.path })
        }

        var filePlanByPath: [String: FilePlan] {
            Dictionary(uniqueKeysWithValues: filePlans.map { ($0.path, $0) })
        }

        var previewStatusByPath: [String: FilePreviewStatus] {
            var result: [String: FilePreviewStatus] = [:]
            for fp in filePlans {
                if case .partial(let inc, let total) = fp.mode {
                    result[fp.path] = .partial(includedHunks: inc, totalHunks: total)
                }
            }
            for conflict in conflicts {
                result[conflict.path] = .conflict(conflict.reason)
            }
            for skipped in skippedPaths where result[skipped] == nil {
                result[skipped] = .skipped
            }
            return result
        }
    }

    // MARK: - Tool-Call Edit Fingerprinting Types

    struct ToolEditSnippet: Equatable, Sendable {
        var oldLines: [String]
        var newLines: [String]
        var isFullWrite: Bool = false
    }

    struct ToolEditEvidence: Equatable, Sendable {
        var snippets: [ToolEditSnippet] = []
        var hasShellCommands: Bool = false
        var hasUnresolvedEditTools: Bool = false
    }

    enum MergeOutcome: Equatable, Sendable {
        case merged(Data)
        case conflict
    }

    // MARK: - Working Tree & Staged Content Fingerprints (TOCTOU Guard)

    /// Captures the current `HEAD` OID and explicit presence/SHA-256 digests of the on-disk working-tree files for `paths`.
    static func captureWorkingTreeFingerprint(
        for paths: [String],
        in repoURL: URL
    ) async -> WorkingTreeFingerprint {
        let headOID = try? await Git.head(in: repoURL)
        var digests: [String: FileDigest] = [:]
        digests.reserveCapacity(paths.count)
        for path in Set(paths) {
            let url = repoURL.appendingPathComponent(path)
            if let data = try? Data(contentsOf: url) {
                digests[path] = .present(Data(SHA256.hash(data: data)))
            } else {
                digests[path] = .missing
            }
        }
        return WorkingTreeFingerprint(headOID: headOID, fileDigestsByPath: digests)
    }

    /// Computes explicit digests of the exact staged content that `plan` would commit for each path,
    /// distinguishing deletions from 0-byte files and allowing callers to verify whether a re-planned
    /// commit after concurrent edits produces the exact same session payload.
    static func computeStagedPayloadDigests(for plan: Plan) async -> [String: StagedPayloadDigest]? {
        var digests: [String: StagedPayloadDigest] = [:]
        for change in plan.whole {
            if change.kind == .deleted {
                digests[change.path] = .deleted
            } else {
                let url = plan.repoURL.appendingPathComponent(change.path)
                guard let data = try? Data(contentsOf: url) else { return nil }
                digests[change.path] = .content(Data(SHA256.hash(data: data)))
            }
        }
        for item in plan.partial {
            guard let sides = try? await WorkingTree.partialSides(of: item.change, in: plan.repoURL) else {
                return nil
            }
            let moved = WorkingTree.relocate(item.excluded, old: sides.oldText, new: sides.newText, hunks: sides.hunks)
            guard moved.lost == 0,
                  let partialData = WorkingTree.partialContent(
                    old: sides.old,
                    new: sides.new,
                    hunks: sides.hunks,
                    excluded: moved.lines
                  ) else {
                return nil
            }
            digests[item.change.path] = .content(Data(SHA256.hash(data: partialData)))
        }
        return digests
    }

    // MARK: - Public Entry Point

    /// Computes a hunk-accurate commit plan for `thread` against `workingTreeChanges`.
    static func plan(
        thread: AgentThreadRecord,
        childThreads: [AgentThreadRecord] = [],
        peerThreads: [AgentThreadRecord] = [],
        peerChildThreadsByPeerID: [UUID: [AgentThreadRecord]] = [:],
        files: [TurnChangedFile],
        workingTreeChanges: [FileChange],
        isInitial: Bool,
        in repoURL: URL
    ) async throws -> Plan {
        let matched = filterWorkingTreeChanges(workingTreeChanges, matching: files)
        guard !matched.isEmpty else {
            return Plan(
                repoURL: repoURL,
                isInitial: isInitial,
                whole: [],
                partial: [],
                skippedPaths: [],
                conflicts: [],
                filePlans: []
            )
        }

        // Precompute `SessionFileAttribution.TurnAttribution` once per peer turn (passing its descendant subagents)
        // so inner file/turn loops stay O(peerTurns) instead of re-parsing JSON O(files * turns * peerTurns) times.
        let peerTurnIndex = buildPeerTurnAttributionIndex(
            targetThreadID: thread.id,
            peerThreads: peerThreads,
            peerChildThreadsByPeerID: peerChildThreadsByPeerID,
            repoURL: repoURL
        )

        var whole: [FileChange] = []
        var partial: [WorkingTree.PartialFile] = []
        var skippedPaths: [String] = []
        var conflicts: [FileConflict] = []
        var filePlans: [FilePlan] = []

        for change in matched {
            try Task.checkCancellation()
            let outcome = await planSingleFile(
                change: change,
                thread: thread,
                childThreads: childThreads,
                peerTurnIndex: peerTurnIndex,
                isInitial: isInitial,
                in: repoURL
            )
            switch outcome {
            case .whole:
                whole.append(change)
                filePlans.append(FilePlan(path: change.path, mode: .whole, excludedLineCount: 0))
            case .partial(let excluded, let includedHunks, let totalHunks):
                partial.append(WorkingTree.PartialFile(change: change, excluded: excluded))
                filePlans.append(FilePlan(
                    path: change.path,
                    mode: .partial(includedHunks: includedHunks, totalHunks: totalHunks),
                    excludedLineCount: excluded.count
                ))
            case .skip:
                skippedPaths.append(change.path)
            case .conflict(let reason):
                conflicts.append(FileConflict(path: change.path, reason: reason))
            }
        }

        return Plan(
            repoURL: repoURL,
            isInitial: isInitial,
            whole: whole,
            partial: partial,
            skippedPaths: skippedPaths,
            conflicts: conflicts,
            filePlans: filePlans
        )
    }

    /// Filters working-tree changes matching any path (or old path) in `files`.
    static func filterWorkingTreeChanges(
        _ allChanges: [FileChange],
        matching files: [TurnChangedFile]
    ) -> [FileChange] {
        guard !files.isEmpty else { return [] }
        var expectedPaths: Set<String> = []
        for file in files {
            expectedPaths.insert(file.path)
            if let old = file.oldPath, !old.isEmpty {
                expectedPaths.insert(old)
            }
        }
        return allChanges.filter { change in
            expectedPaths.contains(change.path)
                || (change.oldPath.map { expectedPaths.contains($0) } ?? false)
        }
    }

    // MARK: - Internal Planning Types & Peer Attribution Cache

    enum SingleFileOutcome {
        case whole
        case partial(excluded: Set<ChangeLine>, includedHunks: Int, totalHunks: Int)
        case skip
        case conflict(ConflictReason)
    }

    struct TurnFileEntry {
        var turn: AgentTurnRecord
        var file: TurnChangedFile
        var trackedPaths: Set<String>
    }

    struct IndexedPeerTurn {
        var peerThreadIsRunning: Bool
        var turn: AgentTurnRecord
        var childThreads: [AgentThreadRecord]
        var attribution: SessionFileAttribution.TurnAttribution
        var changedFilePaths: Set<String>
        var rawSnapshotPaths: Set<String>?
        var hasActiveChildThread: Bool
    }

    struct PeerTurnIndex {
        var entries: [IndexedPeerTurn]
    }

    private static func buildPeerTurnAttributionIndex(
        targetThreadID: UUID,
        peerThreads: [AgentThreadRecord],
        peerChildThreadsByPeerID: [UUID: [AgentThreadRecord]],
        repoURL: URL
    ) -> PeerTurnIndex {
        var exemptThreadIDs: Set<UUID> = []
        for peer in peerThreads {
            let peerChildren = peerChildThreadsByPeerID[peer.id] ?? []
            if SessionFileAttribution.isSourceLinkedReadOnlyReview(
                peer,
                childThreads: peerChildren,
                forSourceThreadID: targetThreadID,
                repoRoot: repoURL
            ) {
                exemptThreadIDs.insert(peer.id)
                for child in peerChildren {
                    exemptThreadIDs.insert(child.id)
                }
            }
        }
        var entries: [IndexedPeerTurn] = []
        for peer in peerThreads where !exemptThreadIDs.contains(peer.id) {
            let peerChildren = peerChildThreadsByPeerID[peer.id] ?? []
            for peerTurn in peer.turns {
                let matchedChildren = matchingChildThreads(for: peerTurn, from: peerChildren)
                let attr = SessionFileAttribution.analyze(
                    items: peerTurn.items,
                    childThreads: matchedChildren,
                    repoRoot: repoURL
                )
                var paths: Set<String> = []
                for f in peerTurn.changedFiles {
                    paths.insert(f.path)
                    if let old = f.oldPath, !old.isEmpty {
                        paths.insert(old)
                    }
                }
                for child in matchedChildren {
                    for childTurn in child.turns {
                        for f in childTurn.changedFiles {
                            paths.insert(f.path)
                            if let old = f.oldPath, !old.isEmpty {
                                paths.insert(old)
                            }
                        }
                    }
                }
                let hasActiveChild = matchedChildren.contains { child in
                    child.isRunning || child.turns.contains(where: { $0.status.isActive })
                }
                var rawSnapshotPaths: Set<String>? = peerTurn.rawSnapshotChangedPaths.map { Set($0) }
                if rawSnapshotPaths != nil {
                    for child in matchedChildren {
                        if child.turns.isEmpty {
                            rawSnapshotPaths = nil
                            break
                        }
                        for childTurn in child.turns {
                            guard let childRaw = childTurn.rawSnapshotChangedPaths else {
                                rawSnapshotPaths = nil
                                break
                            }
                            rawSnapshotPaths?.formUnion(childRaw)
                        }
                        if rawSnapshotPaths == nil { break }
                    }
                }
                entries.append(IndexedPeerTurn(
                    peerThreadIsRunning: peer.isRunning,
                    turn: peerTurn,
                    childThreads: matchedChildren,
                    attribution: attr,
                    changedFilePaths: paths,
                    rawSnapshotPaths: rawSnapshotPaths,
                    hasActiveChildThread: hasActiveChild
                ))
            }
        }
        return PeerTurnIndex(entries: entries)
    }

    // MARK: - Single File Planning

    private static func planSingleFile(
        change: FileChange,
        thread: AgentThreadRecord,
        childThreads: [AgentThreadRecord],
        peerTurnIndex: PeerTurnIndex,
        isInitial: Bool,
        in repoURL: URL
    ) async -> SingleFileOutcome {
        let turnEntries = collectTurnEntries(for: change, in: thread)
        let relatedPaths = buildRelatedPathSet(change: change, turnEntries: turnEntries)
        let peerTouched = anyPeerTouched(thread: thread, peerTurnIndex: peerTurnIndex, relatedPaths: relatedPaths)

        // Verify deletion ownership BEFORE checking `sides.hunks.isEmpty` (so 0-byte empty file deletions
        // by another session cannot bypass ownership checks).
        if change.kind == .deleted {
            let sessionDeleted = turnEntries.contains { $0.file.statusCode.uppercased() == "D" }
            return sessionDeleted ? .whole : .conflict(.overlappingEdit)
        }

        // Verify rename ownership BEFORE slicing hunks so another session's rename of a file edited by this
        // session is never silently committed into this session's commit.
        if change.kind == .renamed {
            let sessionRenamed = turnEntries.contains { entry in
                entry.file.statusCode.uppercased().hasPrefix("R")
                    && (entry.file.path == change.path || entry.file.oldPath == change.oldPath)
            }
            if !sessionRenamed {
                return .conflict(.overlappingEdit)
            }
        }

        // Check whether this file can be sliced as text.
        let sides: WorkingTree.Sides
        do {
            sides = try await WorkingTree.partialSides(of: change, in: repoURL)
        } catch {
            // Binary, UTF-16, symlink, or submodule: safe whole commit only if no external changes mixed in.
            return await planNonTextFile(
                change: change,
                turnEntries: turnEntries,
                peerTouched: peerTouched,
                in: repoURL
            )
        }

        // Metadata-only changes (e.g. pure chmod or pure rename with identical bytes):
        // safe to commit whole only when no other session also touched this file.
        if sides.hunks.isEmpty {
            return peerTouched ? .conflict(.overlappingEdit) : .whole
        }

        // Extract per-turn pure session deltas (applying concurrent secondary attribution when peer turns overlap).
        var replaySteps: [(from: Data, to: Data)] = []
        var sawMissingSnapshot = false

        for entry in turnEntries {
            guard let fromOID = entry.file.fromTreeOID, !fromOID.isEmpty,
                  let toOID = entry.file.toTreeOID, !toOID.isEmpty else {
                sawMissingSnapshot = true
                continue
            }

            let statusUpper = entry.file.statusCode.uppercased()
            let beforePath = entry.file.oldPath ?? entry.file.path
            let afterPath = entry.file.path

            // Only a newly added file may legitimately lack a blob in `fromOID`; for M/R/D a missing `fromOID`
            // blob means the snapshot was GC'd or incomplete and must NOT be treated as an empty file.
            let fromBlob: Data
            if statusUpper == "A" {
                fromBlob = (await Git.blob(rev: fromOID, path: beforePath, in: repoURL)) ?? Data()
            } else {
                guard let loadedFrom = await Git.blob(rev: fromOID, path: beforePath, in: repoURL) else {
                    sawMissingSnapshot = true
                    continue
                }
                fromBlob = loadedFrom
            }

            let toBlob: Data
            if statusUpper == "D" {
                toBlob = Data()
            } else {
                guard let loadedTo = await Git.blob(rev: toOID, path: afterPath, in: repoURL) else {
                    sawMissingSnapshot = true
                    continue
                }
                toBlob = loadedTo
            }

            if fromBlob == toBlob {
                continue
            }

            if HunkPatch.isUTF16(fromBlob) || HunkPatch.isUTF16(toBlob)
                || TextCodec.looksBinary(fromBlob) || TextCodec.looksBinary(toBlob) {
                return await planNonTextFile(
                    change: change,
                    turnEntries: turnEntries,
                    peerTouched: peerTouched,
                    in: repoURL
                )
            }

            // Secondary attribution: check if any peer turn overlapped in time AND touched this file.
            let overlappingPeers = findOverlappingPeerTurns(
                for: entry.turn,
                peerTurnIndex: peerTurnIndex,
                relatedPaths: relatedPaths
            )

            if overlappingPeers.isEmpty {
                replaySteps.append((from: fromBlob, to: toBlob))
            } else {
                let filtered = await filterConcurrentTurnDelta(
                    fromBlob: fromBlob,
                    toBlob: toBlob,
                    turn: entry.turn,
                    childThreads: childThreads,
                    overlappingPeers: overlappingPeers,
                    relatedPaths: relatedPaths,
                    repoURL: repoURL
                )
                switch filtered {
                case .clean(let filteredTo):
                    if filteredTo != fromBlob {
                        replaySteps.append((from: fromBlob, to: filteredTo))
                    }
                case .conflict(let reason):
                    return .conflict(reason)
                }
            }
        }

        // If any turn in the chain lacked a usable snapshot, `replaySteps` is incomplete and must NEVER
        // be used to exclude this session's own later-turn edits. Fall back to tool-evidence attribution.
        if sawMissingSnapshot {
            return await fallbackPlanUsingToolEvidence(
                sides: sides,
                change: change,
                thread: thread,
                childThreads: childThreads,
                peerTurnIndex: peerTurnIndex,
                peerTouched: peerTouched,
                relatedPaths: relatedPaths,
                repoURL: repoURL
            )
        }

        // All snapshots were intact and yielded zero net session delta (e.g. concurrent peer edits were stripped).
        if replaySteps.isEmpty {
            return .skip
        }

        // Replay this session's clean turn deltas onto HEAD using read-only `git merge-file -p`.
        var sessionTarget = sides.old
        for step in replaySteps {
            let mergeOutcome = await mergeThreeWay(current: sessionTarget, base: step.from, other: step.to)
            switch mergeOutcome {
            case .merged(let data):
                sessionTarget = data
            case .conflict:
                return .conflict(.overlappingEdit)
            }
        }

        // Project `sessionTarget` back onto the live `HEAD -> WorkingTree` (`sides.hunks`).
        return await projectTargetOntoWorkingTree(
            sessionTarget: sessionTarget,
            sides: sides,
            change: change
        )
    }

    // MARK: - Non-Text File Handling

    private static func planNonTextFile(
        change: FileChange,
        turnEntries: [TurnFileEntry],
        peerTouched: Bool,
        in repoURL: URL
    ) async -> SingleFileOutcome {
        guard let lastEntry = turnEntries.last,
              let toOID = lastEntry.file.toTreeOID, !toOID.isEmpty else {
            return peerTouched ? .conflict(.nonTextPartialUnsupported) : .whole
        }
        let expectedBlob = await Git.blob(rev: toOID, path: lastEntry.file.path, in: repoURL)
        let liveURL = repoURL.appendingPathComponent(change.path)
        let liveData = try? Data(contentsOf: liveURL)
        if let expectedBlob, let liveData, expectedBlob == liveData, !peerTouched {
            return .whole
        }
        if peerTouched || (expectedBlob != nil && liveData != nil && expectedBlob != liveData) {
            return .conflict(.nonTextPartialUnsupported)
        }
        return .whole
    }

    // MARK: - Concurrent Secondary Attribution (Plan B Core)

    private enum ConcurrentFilterOutcome {
        case clean(Data)
        case conflict(ConflictReason)
    }

    private static func filterConcurrentTurnDelta(
        fromBlob: Data,
        toBlob: Data,
        turn: AgentTurnRecord,
        childThreads: [AgentThreadRecord],
        overlappingPeers: [IndexedPeerTurn],
        relatedPaths: Set<String>,
        repoURL: URL
    ) async -> ConcurrentFilterOutcome {
        let fromText = TextCodec.splitLines(TextCodec.decode(fromBlob))
        let toText = TextCodec.splitLines(TextCodec.decode(toBlob))
        let rawHunks: [Hunk]
        if fromBlob.isEmpty {
            rawHunks = toText.isEmpty ? [] : [Hunk(leftStart: 0, leftCount: 0, rightStart: 0, rightCount: toText.count)]
        } else if toBlob.isEmpty {
            rawHunks = fromText.isEmpty ? [] : [Hunk(leftStart: 0, leftCount: fromText.count, rightStart: 0, rightCount: 0)]
        } else {
            guard let computed = await DiffLoader.computeHunks(old: fromBlob, new: toBlob, ignoreWhitespace: false) else {
                return .conflict(.ambiguousConcurrentEdit)
            }
            rawHunks = computed
        }
        guard !rawHunks.isEmpty else { return .clean(fromBlob) }

        let relevantChildren = matchingChildThreads(for: turn, from: childThreads)
        let selfEvidence = extractToolEditEvidence(
            items: turn.items,
            childThreads: relevantChildren,
            targetPaths: relatedPaths,
            repoRoot: repoURL
        )

        var peerEvidence = ToolEditEvidence()
        for peer in overlappingPeers {
            let evidence = extractToolEditEvidence(
                items: peer.turn.items,
                childThreads: peer.childThreads,
                targetPaths: relatedPaths,
                repoRoot: repoURL
            )
            peerEvidence.snippets.append(contentsOf: evidence.snippets)
            if evidence.hasShellCommands { peerEvidence.hasShellCommands = true }
            if evidence.hasUnresolvedEditTools { peerEvidence.hasUnresolvedEditTools = true }
        }

        var excludedFromTurn = Set<ChangeLine>()
        var keptHunkCount = 0

        for hunk in rawHunks {
            let oldSlice = Array(fromText[hunk.leftStart..<min(hunk.leftStart + hunk.leftCount, fromText.count)])
            let newSlice = Array(toText[hunk.rightStart..<min(hunk.rightStart + hunk.rightCount, toText.count)])

            let matchesSelf = evidenceMatchesHunk(selfEvidence, oldLines: oldSlice, newLines: newSlice)
            let matchesPeer = evidenceMatchesHunk(peerEvidence, oldLines: oldSlice, newLines: newSlice)

            if matchesSelf && !matchesPeer {
                keptHunkCount += 1
            } else if !matchesSelf && matchesPeer {
                excludedFromTurn.formUnion(changeLines(of: hunk, oldText: fromText, newText: toText))
            } else if matchesSelf && matchesPeer {
                return .conflict(.overlappingEdit)
            } else {
                // Neither side's structured snippets matched this hunk directly.
                let selfFullyObservable = !selfEvidence.hasShellCommands
                    && !selfEvidence.hasUnresolvedEditTools
                    && !selfEvidence.snippets.isEmpty
                let peerFullyObservable = !peerEvidence.hasShellCommands
                    && !peerEvidence.hasUnresolvedEditTools
                    && !peerEvidence.snippets.isEmpty
                let peerHasOpaque = peerEvidence.hasShellCommands || peerEvidence.hasUnresolvedEditTools
                let selfHasOpaque = selfEvidence.hasShellCommands || selfEvidence.hasUnresolvedEditTools

                if selfFullyObservable && peerHasOpaque {
                    excludedFromTurn.formUnion(changeLines(of: hunk, oldText: fromText, newText: toText))
                } else if peerFullyObservable && selfHasOpaque {
                    keptHunkCount += 1
                } else {
                    return .conflict(.ambiguousConcurrentEdit)
                }
            }
        }

        if excludedFromTurn.isEmpty {
            return .clean(toBlob)
        }
        if keptHunkCount == 0 {
            return .clean(fromBlob)
        }
        guard let filteredData = WorkingTree.partialContent(
            old: fromBlob,
            new: toBlob,
            hunks: rawHunks,
            excluded: excludedFromTurn
        ) else {
            return .conflict(.ambiguousConcurrentEdit)
        }
        return .clean(filteredData)
    }

    // MARK: - Fallback When Snapshots Are Missing or Incomplete

    private static func fallbackPlanUsingToolEvidence(
        sides: WorkingTree.Sides,
        change: FileChange,
        thread: AgentThreadRecord,
        childThreads: [AgentThreadRecord],
        peerTurnIndex: PeerTurnIndex,
        peerTouched: Bool,
        relatedPaths: Set<String>,
        repoURL: URL
    ) async -> SingleFileOutcome {
        let selfEvidence = extractToolEditEvidence(
            items: thread.turns.flatMap(\.items),
            childThreads: childThreads,
            targetPaths: relatedPaths,
            repoRoot: repoURL
        )

        var peerEvidence = ToolEditEvidence()
        if peerTouched {
            for peer in peerTurnIndex.entries {
                let touches = peerEntryTouches(peer, threadTurns: thread.turns, relatedPaths: relatedPaths)
                guard touches else { continue }
                let ev = extractToolEditEvidence(
                    items: peer.turn.items,
                    childThreads: peer.childThreads,
                    targetPaths: relatedPaths,
                    repoRoot: repoURL
                )
                peerEvidence.snippets.append(contentsOf: ev.snippets)
                if ev.hasShellCommands { peerEvidence.hasShellCommands = true }
                if ev.hasUnresolvedEditTools { peerEvidence.hasUnresolvedEditTools = true }
            }
        }

        if !peerTouched && selfEvidence.snippets.isEmpty {
            return .whole
        }

        var excluded = Set<ChangeLine>()
        var includedCount = 0
        for hunk in sides.hunks {
            let oldSlice = Array(sides.oldText[hunk.leftStart..<min(hunk.leftStart + hunk.leftCount, sides.oldText.count)])
            let newSlice = Array(sides.newText[hunk.rightStart..<min(hunk.rightStart + hunk.rightCount, sides.newText.count)])

            let matchesSelf = evidenceMatchesHunk(selfEvidence, oldLines: oldSlice, newLines: newSlice)
            let matchesPeer = peerTouched && evidenceMatchesHunk(peerEvidence, oldLines: oldSlice, newLines: newSlice)

            if matchesSelf && !matchesPeer {
                includedCount += 1
            } else if !matchesSelf && matchesPeer {
                excluded.formUnion(changeLines(of: hunk, oldText: sides.oldText, newText: sides.newText))
            } else if matchesSelf && matchesPeer {
                return .conflict(.overlappingEdit)
            } else if !peerTouched {
                includedCount += 1
            } else {
                return .conflict(.ambiguousConcurrentEdit)
            }
        }

        if includedCount == 0 { return .skip }
        if excluded.isEmpty { return .whole }
        guard WorkingTree.partialContent(old: sides.old, new: sides.new, hunks: sides.hunks, excluded: excluded) != nil else {
            return .conflict(.ambiguousConcurrentEdit)
        }
        return .partial(excluded: excluded, includedHunks: includedCount, totalHunks: sides.hunks.count)
    }

    // MARK: - Turn & Peer Discovery Helpers

    private static func collectTurnEntries(
        for change: FileChange,
        in thread: AgentThreadRecord
    ) -> [TurnFileEntry] {
        var trackedPaths: Set<String> = [change.path]
        if let old = change.oldPath, !old.isEmpty {
            trackedPaths.insert(old)
        }
        var reversed: [TurnFileEntry] = []
        for turn in thread.turns.reversed() {
            guard let matchedFile = turn.changedFiles.first(where: { file in
                trackedPaths.contains(file.path)
                    || (file.oldPath.map { trackedPaths.contains($0) } ?? false)
            }) else {
                continue
            }
            var stepPaths: Set<String> = [matchedFile.path]
            if let old = matchedFile.oldPath, !old.isEmpty {
                stepPaths.insert(old)
                trackedPaths.insert(old)
            }
            trackedPaths.insert(matchedFile.path)
            reversed.append(TurnFileEntry(turn: turn, file: matchedFile, trackedPaths: stepPaths))
        }
        return reversed.reversed()
    }

    private static func buildRelatedPathSet(
        change: FileChange,
        turnEntries: [TurnFileEntry]
    ) -> Set<String> {
        var paths: Set<String> = [change.path]
        if let old = change.oldPath, !old.isEmpty {
            paths.insert(old)
        }
        for entry in turnEntries {
            paths.formUnion(entry.trackedPaths)
        }
        return paths
    }

    static func matchingChildThreads(
        for turn: AgentTurnRecord,
        from childThreads: [AgentThreadRecord]
    ) -> [AgentThreadRecord] {
        guard !childThreads.isEmpty else { return [] }
        let turnStart = turn.startedAt
        let turnEnd = turn.finishedAt ?? Date()
        var explicitIDs: Set<UUID> = []
        for item in turn.items {
            if case .subagent(_, _, _, _, _, _, _, _, _, let childID, _, _, _) = item.kind,
               let childID {
                explicitIDs.insert(childID)
            }
        }

        func isCLISpawnedChild(_ child: AgentThreadRecord) -> Bool {
            child.origin != .subagent && child.spawnedByThreadID != nil
        }

        func overlappingTurns(of child: AgentThreadRecord) -> [AgentTurnRecord] {
            child.turns.filter { childTurn in
                if childTurn.finishedAt == nil
                    && !child.isRunning
                    && !childTurn.status.isActive {
                    return false
                }
                let childEnd = childTurn.finishedAt ?? turnEnd
                return childTurn.startedAt <= turnEnd && childEnd >= turnStart
            }
        }

        var matchedByID: [UUID: AgentThreadRecord] = [:]
        for child in childThreads {
            if isCLISpawnedChild(child) {
                let scopedTurns = overlappingTurns(of: child)
                if !scopedTurns.isEmpty {
                    var scoped = child
                    scoped.turns = scopedTurns
                    matchedByID[child.id] = scoped
                }
            } else if explicitIDs.contains(child.id)
                        || (child.createdAt <= turnEnd && (child.updatedAt >= turnStart || child.createdAt >= turnStart)) {
                matchedByID[child.id] = child
            }
        }

        var grew = true
        while grew {
            grew = false
            for child in childThreads where matchedByID[child.id] == nil {
                let parentMatched = (child.parentThreadID.map { matchedByID[$0] != nil } ?? false)
                    || (child.spawnedByThreadID.map { matchedByID[$0] != nil } ?? false)
                guard parentMatched else { continue }

                if isCLISpawnedChild(child) {
                    let scopedTurns = overlappingTurns(of: child)
                    if !scopedTurns.isEmpty {
                        var scoped = child
                        scoped.turns = scopedTurns
                        matchedByID[child.id] = scoped
                        grew = true
                    }
                } else {
                    matchedByID[child.id] = child
                    grew = true
                }
            }
        }
        return childThreads.compactMap { matchedByID[$0.id] }
    }

    private static func peerEffectiveWindow(for entry: IndexedPeerTurn) -> (start: Date, end: Date, isActive: Bool) {
        let peerTurn = entry.turn
        let isActive = entry.peerThreadIsRunning || peerTurn.status.isActive || entry.hasActiveChildThread
        let childStarts = entry.childThreads.flatMap(\.turns).map(\.startedAt)
        let childEnds = entry.childThreads.flatMap(\.turns).compactMap(\.finishedAt)
        let start = ([peerTurn.startedAt] + childStarts).min() ?? peerTurn.startedAt
        let end: Date
        if isActive {
            end = Date()
        } else {
            let baseEnd = peerTurn.finishedAt ?? peerTurn.startedAt
            end = max(baseEnd, childEnds.max() ?? baseEnd)
        }
        return (start, end, isActive)
    }

    private static func findOverlappingPeerTurns(
        for turn: AgentTurnRecord,
        peerTurnIndex: PeerTurnIndex,
        relatedPaths: Set<String>
    ) -> [IndexedPeerTurn] {
        guard !peerTurnIndex.entries.isEmpty else { return [] }
        let turnStart = turn.startedAt
        let turnEnd = turn.finishedAt ?? Date()
        var overlapping: [IndexedPeerTurn] = []

        for entry in peerTurnIndex.entries {
            let window = peerEffectiveWindow(for: entry)
            guard window.start <= turnEnd && window.end >= turnStart else {
                continue
            }
            if !entry.changedFilePaths.isDisjoint(with: relatedPaths)
                || !entry.attribution.editedPaths.isDisjoint(with: relatedPaths) {
                overlapping.append(entry)
                continue
            }
            if entry.attribution.hasShellCommands || entry.attribution.hasUnresolvedEditTools {
                // If this settled peer turn (including its child subagents) has an unfiltered Git snapshot
                // with zero modifications to any of `relatedPaths`, it cannot have touched `relatedPaths`.
                if !window.isActive, let rawPaths = entry.rawSnapshotPaths {
                    if !rawPaths.isDisjoint(with: relatedPaths) {
                        overlapping.append(entry)
                    }
                } else {
                    overlapping.append(entry)
                }
            }
        }
        return overlapping
    }

    private static func peerEntryTouches(
        _ entry: IndexedPeerTurn,
        threadTurns: [AgentTurnRecord],
        relatedPaths: Set<String>
    ) -> Bool {
        if !entry.changedFilePaths.isDisjoint(with: relatedPaths)
            || !entry.attribution.editedPaths.isDisjoint(with: relatedPaths) {
            return true
        }
        guard entry.attribution.hasShellCommands || entry.attribution.hasUnresolvedEditTools else {
            return false
        }
        let window = peerEffectiveWindow(for: entry)
        if !window.isActive, let rawPaths = entry.rawSnapshotPaths {
            return !rawPaths.isDisjoint(with: relatedPaths)
        }
        let now = Date()
        return threadTurns.contains { turn in
            let turnEnd = turn.finishedAt ?? now
            return window.start <= turnEnd && window.end >= turn.startedAt
        }
    }

    private static func anyPeerTouched(
        thread: AgentThreadRecord,
        peerTurnIndex: PeerTurnIndex,
        relatedPaths: Set<String>
    ) -> Bool {
        peerTurnIndex.entries.contains { entry in
            peerEntryTouches(entry, threadTurns: thread.turns, relatedPaths: relatedPaths)
        }
    }
}
