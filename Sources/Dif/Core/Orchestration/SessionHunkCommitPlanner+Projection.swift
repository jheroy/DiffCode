import Foundation

extension SessionHunkCommitPlanner {
    // MARK: - Read-Only 3-Way Merge (`git merge-file -p`)

    /// Replays `base -> other` onto `current` completely in a temporary directory using `git merge-file -p`.
    /// Never touches the repository working tree, index, or `index.lock`.
    /// Avoids `--diff-algorithm` flags so macOS 14's Apple Git (< 2.44) works reliably without exit code 129.
    static func mergeThreeWay(current: Data, base: Data, other: Data) async -> MergeOutcome {
        if base == other { return .merged(current) }
        if current == base { return .merged(other) }
        if current == other { return .merged(current) }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-hunk-merge-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        } catch {
            return .conflict
        }
        defer { try? FileManager.default.removeItem(at: scratch) }

        let currentURL = scratch.appendingPathComponent("current")
        let baseURL = scratch.appendingPathComponent("base")
        let otherURL = scratch.appendingPathComponent("other")
        do {
            try current.write(to: currentURL)
            try base.write(to: baseURL)
            try other.write(to: otherURL)
        } catch {
            return .conflict
        }

        do {
            let mergedData = try await Git.run(
                ["merge-file", "-p", currentURL.path, baseURL.path, otherURL.path],
                in: scratch,
                okStatuses: [0]
            )
            return .merged(mergedData)
        } catch {
            return .conflict
        }
    }

    // MARK: - Projecting Session Target Onto Live Working Tree

    static func projectTargetOntoWorkingTree(
        sessionTarget: Data,
        sides: WorkingTree.Sides,
        change: FileChange
    ) async -> SingleFileOutcome {
        if sessionTarget == sides.old {
            return .skip
        }
        if sessionTarget == sides.new {
            return .whole
        }

        // New / untracked file: HEAD is empty, `sides.hunks` is a single insert hunk covering the whole file.
        if change.kind == .untracked || change.kind == .added || sides.old.isEmpty {
            return await projectNewFileTarget(sessionTarget: sessionTarget, sides: sides)
        }

        let sText = TextCodec.splitLines(TextCodec.decode(sessionTarget))
        guard let hunksHeadToS = await DiffLoader.computeHunks(old: sides.old, new: sessionTarget, ignoreWhitespace: false) else {
            return .conflict(.overlappingEdit)
        }
        if hunksHeadToS.isEmpty {
            return .skip
        }

        var excluded = Set<ChangeLine>()
        var includedHunkCount = 0
        let totalHunks = sides.hunks.count

        for wtHunk in sides.hunks {
            let wtLeftRange = wtHunk.leftStart..<(wtHunk.leftStart + wtHunk.leftCount)
            let wtRightEnd = min(wtHunk.rightStart + wtHunk.rightCount, sides.newText.count)
            let wtSlice = Array(sides.newText[wtHunk.rightStart..<wtRightEnd])

            let rawOverlapping = hunksHeadToS.filter { sHunk in
                hunksOverlapOnOldSide(wtHunk, sHunk)
            }

            // Exclude retracted pure-insert boundary hunks from `overlappingSHunks`: if session A purely inserted
            // lines right at the start/end boundary of `wtHunk` (e.g. before line 5), then those inserted lines were
            // reverted while peer B edited line 4, those retracted lines do not appear in `wtSlice` and must NOT
            // trigger a false-positive overlap conflict against peer B's unrelated edit.
            var ignoredBoundaryInsertions: [Hunk] = []
            let overlappingSHunks = rawOverlapping.filter { sHunk in
                guard wtHunk.leftCount > 0,
                      sHunk.leftCount == 0,
                      sHunk.rightCount > 0,
                      (sHunk.leftStart == wtHunk.leftStart || sHunk.leftStart == wtHunk.leftStart + wtHunk.leftCount) else {
                    return true
                }
                let sInsEnd = min(sHunk.rightStart + sHunk.rightCount, sText.count)
                let insertedLines = Array(sText[sHunk.rightStart..<sInsEnd])
                let stillPresentInWT = !insertedLines.isEmpty
                    && containsContiguousSubsequence(needle: insertedLines, in: wtSlice)
                if !stillPresentInWT {
                    ignoredBoundaryInsertions.append(sHunk)
                    return false
                }
                return true
            }

            if overlappingSHunks.isEmpty {
                // This working-tree hunk is untouched in `sessionTarget` -> belongs purely to another session / local edit.
                excluded.formUnion(changeLines(of: wtHunk, oldText: sides.oldText, newText: sides.newText))
                continue
            }

            // Reconstruct what `sessionTarget` contains across `wtLeftRange`, excluding any retracted boundary
            // insertions that sit directly at the boundary of `wtLeftRange`.
            guard let sSpan = projectedNewRange(
                forOldRange: wtLeftRange,
                using: hunksHeadToS,
                excludingBoundaryInsertions: ignoredBoundaryInsertions,
                oldLineCount: sides.oldText.count,
                newLineCount: sText.count
            ) else {
                return .conflict(.overlappingEdit)
            }

            let sSlice = Array(sText[sSpan.lowerBound..<sSpan.upperBound])

            if sSlice == wtSlice && overlappingSHunks.allSatisfy({ isContainedOnOldSide($0, within: wtHunk) }) {
                // Exact match: this working-tree hunk belongs cleanly to this session.
                includedHunkCount += 1
                continue
            }

            // Check for clean adjacent insertion (e.g. session A added lines, session B appended adjacent lines
            // immediately next to them so diff merged them into one hunk).
            if let splitExcluded = await trySplitAdjacentInsertHunk(
                wtHunk: wtHunk,
                sSlice: sSlice,
                wtSlice: wtSlice,
                overlappingSHunks: overlappingSHunks,
                oldText: sides.oldText,
                newText: sides.newText
            ) {
                excluded.formUnion(splitExcluded)
                includedHunkCount += 1
                continue
            }

            // Otherwise, the same region was modified differently in `WT` vs `sessionTarget` -> real overlap.
            return .conflict(.overlappingEdit)
        }

        if includedHunkCount == 0 {
            return .skip
        }
        if excluded.isEmpty {
            return .whole
        }

        // Safety invariant: verify `WorkingTree.partialContent` cleanly constructs a valid partial commit payload.
        guard let partialData = WorkingTree.partialContent(
            old: sides.old,
            new: sides.new,
            hunks: sides.hunks,
            excluded: excluded
        ) else {
            return .conflict(.overlappingEdit)
        }
        if partialData == sides.old {
            return .skip
        }
        if partialData == sides.new {
            return .whole
        }
        return .partial(excluded: excluded, includedHunks: includedHunkCount, totalHunks: totalHunks)
    }

    private static func projectNewFileTarget(
        sessionTarget: Data,
        sides: WorkingTree.Sides
    ) async -> SingleFileOutcome {
        guard let diffSToWT = await DiffLoader.computeHunks(old: sessionTarget, new: sides.new, ignoreWhitespace: false) else {
            return .conflict(.overlappingEdit)
        }
        if diffSToWT.isEmpty {
            return .whole
        }
        // Only clean pure-append / pure-insert additions by another session can be split safely on a new file.
        guard diffSToWT.allSatisfy({ $0.leftCount == 0 }) else {
            return .conflict(.overlappingEdit)
        }
        var excluded = Set<ChangeLine>()
        for hunk in diffSToWT {
            for lineIdx in hunk.rightStart..<min(hunk.rightStart + hunk.rightCount, sides.newText.count) {
                excluded.insert(ChangeLine(removed: false, line: lineIdx, text: sides.newText[lineIdx]))
            }
        }
        guard !excluded.isEmpty,
              let partialData = WorkingTree.partialContent(
                old: sides.old,
                new: sides.new,
                hunks: sides.hunks,
                excluded: excluded
              ),
              !partialData.isEmpty else {
            return .conflict(.overlappingEdit)
        }
        return .partial(excluded: excluded, includedHunks: 1, totalHunks: 1 + diffSToWT.count)
    }

    /// Handles the common case where session A and session B added lines right next to each other
    /// so `HEAD -> WT` merged them into a single hunk. If `sSlice` is a clean subsequence of `wtSlice`
    /// with only extra insertions from the peer (and `old` deletions match `sessionTarget`), returns the
    /// peer-only added lines to exclude.
    private static func trySplitAdjacentInsertHunk(
        wtHunk: Hunk,
        sSlice: [String],
        wtSlice: [String],
        overlappingSHunks: [Hunk],
        oldText: [String],
        newText: [String]
    ) async -> Set<ChangeLine>? {
        guard !sSlice.isEmpty, wtSlice.count > sSlice.count else { return nil }
        guard overlappingSHunks.allSatisfy({ isContainedOnOldSide($0, within: wtHunk) }) else { return nil }

        var sDeletedOldIndices = Set<Int>()
        for sh in overlappingSHunks {
            for idx in sh.leftStart..<(sh.leftStart + sh.leftCount) {
                sDeletedOldIndices.insert(idx)
            }
        }
        let wtDeletedOldIndices = Set(wtHunk.leftStart..<(wtHunk.leftStart + wtHunk.leftCount))
        guard sDeletedOldIndices == wtDeletedOldIndices else { return nil }

        let sData = Data(sSlice.map { $0 + "\n" }.joined().utf8)
        let wtData = Data(wtSlice.map { $0 + "\n" }.joined().utf8)
        guard let innerHunks = await DiffLoader.computeHunks(old: sData, new: wtData, ignoreWhitespace: false),
              !innerHunks.isEmpty,
              innerHunks.allSatisfy({ $0.leftCount == 0 && $0.rightCount > 0 }) else {
            return nil
        }

        var extraExcluded = Set<ChangeLine>()
        for ih in innerHunks {
            for offset in ih.rightStart..<(ih.rightStart + ih.rightCount) {
                let globalLine = wtHunk.rightStart + offset
                guard newText.indices.contains(globalLine) else { return nil }
                extraExcluded.insert(ChangeLine(removed: false, line: globalLine, text: newText[globalLine]))
            }
        }
        return extraExcluded.isEmpty ? nil : extraExcluded
    }

    // MARK: - Hunk Geometry Helpers

    private static func hunksOverlapOnOldSide(_ a: Hunk, _ b: Hunk) -> Bool {
        let aStart = a.leftStart
        let aEnd = a.leftStart + a.leftCount
        let bStart = b.leftStart
        let bEnd = b.leftStart + b.leftCount
        if a.leftCount == 0 && b.leftCount == 0 {
            return aStart == bStart
        }
        if a.leftCount == 0 {
            return aStart >= bStart && aStart <= bEnd
        }
        if b.leftCount == 0 {
            return bStart >= aStart && bStart <= aEnd
        }
        return aStart < bEnd && bStart < aEnd
    }

    private static func isContainedOnOldSide(_ inner: Hunk, within outer: Hunk) -> Bool {
        let innerStart = inner.leftStart
        let innerEnd = inner.leftStart + inner.leftCount
        let outerStart = outer.leftStart
        let outerEnd = outer.leftStart + outer.leftCount
        return innerStart >= outerStart && innerEnd <= outerEnd
    }

    private static func projectedNewRange(
        forOldRange oldRange: Range<Int>,
        using hunks: [Hunk],
        excludingBoundaryInsertions ignored: [Hunk] = [],
        oldLineCount: Int,
        newLineCount: Int
    ) -> Range<Int>? {
        guard oldRange.lowerBound >= 0, oldRange.upperBound <= oldLineCount else { return nil }
        let startNew = mapOldBoundaryToNew(
            oldRange.lowerBound,
            isStart: true,
            hunks: hunks,
            ignoredBoundaryInsertions: ignored,
            newLineCount: newLineCount
        )
        let endNew = mapOldBoundaryToNew(
            oldRange.upperBound,
            isStart: false,
            hunks: hunks,
            ignoredBoundaryInsertions: ignored,
            newLineCount: newLineCount
        )
        guard startNew <= endNew, startNew >= 0, endNew <= newLineCount else { return nil }
        return startNew..<endNew
    }

    private static func mapOldBoundaryToNew(
        _ oldIndex: Int,
        isStart: Bool,
        hunks: [Hunk],
        ignoredBoundaryInsertions: [Hunk],
        newLineCount: Int
    ) -> Int {
        var delta = 0
        for h in hunks {
            let hOldStart = h.leftStart
            let hOldEnd = h.leftStart + h.leftCount
            if h.leftCount == 0 {
                if hOldStart < oldIndex {
                    delta += h.rightCount
                } else if hOldStart == oldIndex {
                    let isIgnored = ignoredBoundaryInsertions.contains(h)
                    if isStart {
                        // Normal pure insertion at start belongs inside the range; an ignored boundary insertion stays BEFORE start.
                        if isIgnored {
                            delta += h.rightCount
                        } else {
                            return min(newLineCount, max(0, oldIndex + delta))
                        }
                    } else {
                        // Normal pure insertion at end belongs inside the range; an ignored boundary insertion stays AFTER end.
                        if !isIgnored {
                            delta += h.rightCount
                        }
                    }
                } else {
                    break
                }
            } else {
                if hOldEnd <= oldIndex {
                    delta += (h.rightCount - h.leftCount)
                } else if hOldStart < oldIndex && oldIndex < hOldEnd {
                    return isStart ? h.rightStart : (h.rightStart + h.rightCount)
                } else {
                    break
                }
            }
        }
        return min(newLineCount, max(0, oldIndex + delta))
    }

    static func changeLines(of hunk: Hunk, oldText: [String], newText: [String]) -> Set<ChangeLine> {
        var lines = Set<ChangeLine>()
        for idx in hunk.leftStart..<min(hunk.leftStart + hunk.leftCount, oldText.count) {
            lines.insert(ChangeLine(removed: true, line: idx, text: oldText[idx]))
        }
        for idx in hunk.rightStart..<min(hunk.rightStart + hunk.rightCount, newText.count) {
            lines.insert(ChangeLine(removed: false, line: idx, text: newText[idx]))
        }
        return lines
    }
}
