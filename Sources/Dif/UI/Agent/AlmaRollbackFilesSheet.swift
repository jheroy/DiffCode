import SwiftUI

/// Confirmation sheet shown before restoring working-tree files to a turn's pre-turn checkpoint.
struct AlmaRollbackFilesSheet: View {
    let turnNumber: Int
    let files: [TurnChangedFile]
    var repoRootPath: String? = nil
    var includesSubsequentTurnChanges: Bool = false
    var onOpenFileDiff: ((TurnChangedFile) -> Void)? = nil
    let onConfirm: (_ rollbackConversationToo: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var rollbackConversationToo: Bool
    @State private var selectedFileID: String?
    @State private var previewDiffText: String = ""
    @State private var isLoadingPreview = false

    init(
        turnNumber: Int,
        files: [TurnChangedFile],
        repoRootPath: String? = nil,
        includesSubsequentTurnChanges: Bool = false,
        initialRollbackConversationToo: Bool = false,
        onOpenFileDiff: ((TurnChangedFile) -> Void)? = nil,
        onConfirm: @escaping (_ rollbackConversationToo: Bool) -> Void
    ) {
        self.turnNumber = turnNumber
        self.files = files
        self.repoRootPath = repoRootPath
        self.includesSubsequentTurnChanges = includesSubsequentTurnChanges
        self.onOpenFileDiff = onOpenFileDiff
        self.onConfirm = onConfirm
        _rollbackConversationToo = State(initialValue: initialRollbackConversationToo)
    }

    private var selectedFile: TurnChangedFile? {
        if let selectedFileID, let match = files.first(where: { $0.id == selectedFileID }) {
            return match
        }
        return nil
    }

    private var totalAdditions: Int {
        files.reduce(0) { $0 + $1.additions }
    }

    private var totalDeletions: Int {
        files.reduce(0) { $0 + $1.deletions }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "arrow.uturn.backward.circle.fill")
                    .font(.ui(size: 22, weight: .semibold))
                    .foregroundStyle(Color.difRemoved)

                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        rollbackConversationToo
                            ? L("Confirm File & Conversation Rollback", "确认回滚文件和会话")
                            : L("Confirm File Rollback", "确认回滚文件")
                    )
                        .font(.ui(size: 14, weight: .semibold))
                        .foregroundStyle(Color.difText)

                    Text(
                        includesSubsequentTurnChanges
                            ? L(
                                "Restore \(files.count) \(files.count == 1 ? "changed file" : "changed files") from Turn #\(turnNumber) onward to the checkpoint before Turn #\(turnNumber) (+\(totalAdditions) -\(totalDeletions)). Uncommitted local edits made afterward will also be reverted. Click any file to preview its diff.",
                                "将第 \(turnNumber) 轮及之后修改的 \(files.count) 个文件恢复到第 \(turnNumber) 轮开始前的检查点（+\(totalAdditions) -\(totalDeletions)），此后的本地未提交改动也会一并还原。点击任意文件可预览 Diff。"
                            )
                            : L(
                                "Restore \(files.count) \(files.count == 1 ? "changed file" : "changed files") to the checkpoint before Turn #\(turnNumber) (+\(totalAdditions) -\(totalDeletions)). Uncommitted local edits made afterward will also be reverted. Click any file to preview its diff.",
                                "将第 \(turnNumber) 轮修改的 \(files.count) 个文件恢复到此轮开始前的检查点（+\(totalAdditions) -\(totalDeletions)），此后的本地未提交改动也会一并还原。点击任意文件可预览 Diff。"
                            )
                    )
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            if files.isEmpty {
                Text(L("No modified files to restore.", "当前没有需要恢复的修改文件。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
                    .frame(maxWidth: .infinity, minHeight: 110)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.difPanel)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.difHairline, lineWidth: 0.75)
                    )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(files) { file in
                            RollbackFileRowView(
                                file: file,
                                isHighlighted: selectedFileID == file.id,
                                canInspect: repoRootPath != nil || onOpenFileDiff != nil,
                                onTap: {
                                    selectedFileID = file.id
                                    if repoRootPath == nil {
                                        onOpenFileDiff?(file)
                                    }
                                }
                            )
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 110, maxHeight: 200)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.difPanel)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.difHairline, lineWidth: 0.75)
                )
            }

            if let activeFile = selectedFile, repoRootPath != nil {
                inlineDiffPreviewPane(for: activeFile)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $rollbackConversationToo) {
                    Text(L("Also rewind conversation from this turn onward", "同时回滚此轮及之后的对话"))
                        .font(.ui(size: 12, weight: .medium))
                        .foregroundStyle(Color.difText)
                }
                .toggleStyle(.checkbox)

                Text(
                    rollbackConversationToo
                        ? L("Both workspace files and turns from #\(turnNumber) onward will be reverted.", "将恢复工作区文件，并移除第 \(turnNumber) 轮及之后的对话记录。")
                        : L("Only workspace files will be restored; conversation messages remain intact.", "仅恢复磁盘上的工作区文件，保留当前全部对话记录。")
                )
                .font(.ui(size: 10.5))
                .foregroundStyle(Color.difText3)
                .padding(.leading, 20)
            }

            HStack(spacing: 8) {
                Spacer()

                Button {
                    dismiss()
                } label: {
                    Text(L("Cancel", "取消"))
                        .font(.ui(size: 12, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 14)
                        .frame(height: UI.s(28))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .difHelp(L("Cancel without rolling back files", "取消并保留当前文件不变"))

                Button {
                    onConfirm(rollbackConversationToo)
                    dismiss()
                } label: {
                    Text(
                        rollbackConversationToo
                            ? L("Confirm Rollback Files & Conversation", "确认回滚文件和会话")
                            : L("Confirm Rollback Files", "确认回滚文件")
                    )
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(Color.difRemoved)
                        .padding(.horizontal, 14)
                        .frame(height: UI.s(28))
                        .liquidGlassControl(.destructive, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(files.isEmpty)
                .opacity(files.isEmpty ? 0.45 : 1)
                .difHelp(
                    includesSubsequentTurnChanges
                        ? L("Restore workspace files from this turn onward to the snapshot before this turn", "将本轮及之后的工作区文件还原至本轮开始前的状态")
                        : L("Restore changed files to their snapshot before this turn", "将变更文件还原至本轮开始前的状态")
                )
            }
        }
        .padding(16)
        .frame(width: 580)
        .background(Color.difWindow)
        .task(id: selectedFileID) {
            guard let activeFile = selectedFile, let repoRootPath, !repoRootPath.isEmpty else {
                previewDiffText = ""
                isLoadingPreview = false
                return
            }
            isLoadingPreview = true
            let loaded = await Self.loadUnifiedDiffPreview(for: activeFile, repoRootPath: repoRootPath)
            guard !Task.isCancelled else { return }
            previewDiffText = loaded
            isLoadingPreview = false
        }
    }

    @ViewBuilder
    private func inlineDiffPreviewPane(for file: TurnChangedFile) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(file.path)
                    .font(.code(10.5, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 6)

                if let onOpenFileDiff {
                    Button {
                        onOpenFileDiff(file)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.ui(size: 10, weight: .medium))
                            Text(L("Open in DiffCode", "在 DiffCode 中打开"))
                                .font(.ui(size: 10, weight: .medium))
                        }
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.difAccent.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Inspect full file diff in DiffCode", "在 DiffCode 主视图打开完整 Diff"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.difSidebar)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if isLoadingPreview {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L("Loading diff preview…", "正在加载 Diff 预览…"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                }
                .frame(maxWidth: .infinity, minHeight: 110, maxHeight: 190)
                .background(Color.difPanel)
            } else if previewDiffText.isEmpty {
                Text(L("No diff lines available for this file.", "暂无可预览的 Diff 内容。"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .frame(maxWidth: .infinity, minHeight: 90, maxHeight: 160)
                    .background(Color.difPanel)
            } else {
                let lines = previewDiffText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.code(10.5))
                                .foregroundStyle(diffLineForeground(for: line))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 1)
                                .background(diffLineBackground(for: line))
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(minHeight: 130, maxHeight: 200)
                .background(Color.difPanel)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.difHairline, lineWidth: 0.75)
        )
    }

    private func diffLineForeground(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
            return .difText3
        }
        if line.hasPrefix("@@") {
            return .difAccent
        }
        if line.hasPrefix("+") {
            return .difAdded
        }
        if line.hasPrefix("-") {
            return .difRemoved
        }
        return .difText2
    }

    private func diffLineBackground(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
            return .clear
        }
        if line.hasPrefix("@@") {
            return Color.difAccent.opacity(0.08)
        }
        if line.hasPrefix("+") {
            return Color.difAdded.opacity(0.10)
        }
        if line.hasPrefix("-") {
            return Color.difRemoved.opacity(0.10)
        }
        return .clear
    }

    /// Loads a compact unified diff preview for `file` inside `repoRootPath` without mutating repository state.
    static func loadUnifiedDiffPreview(for file: TurnChangedFile, repoRootPath: String) async -> String {
        let rawRepoURL = URL(fileURLWithPath: repoRootPath, isDirectory: true)
        let repoURL = await Git.repositoryRoot(for: rawRepoURL) ?? rawRepoURL

        if let toOID = file.toTreeOID, !toOID.isEmpty {
            if let fromOID = file.fromTreeOID, !fromOID.isEmpty {
                var paths = [file.path]
                if let oldPath = file.oldPath, !oldPath.isEmpty, oldPath != file.path {
                    paths.insert(oldPath, at: 0)
                }
                if let diff = try? await Git.runString(["diff", "--no-ext-diff", fromOID, toOID, "--"] + paths, in: repoURL),
                   !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return truncatePreview(diff)
                }
            }
            if let data = await Git.blob(rev: toOID, path: file.path, in: repoURL) {
                return formatAddedBlobPreview(data, path: file.path)
            }
            return ""
        }

        if file.isUntracked && file.statusCode.uppercased() == "A" {
            let fileURL = repoURL.appendingPathComponent(file.path, isDirectory: false)
            if let handle = try? FileHandle(forReadingFrom: fileURL) {
                defer { try? handle.close() }
                if let data = try? handle.read(upToCount: 128_000) {
                    let totalBytes = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue
                    return formatAddedBlobPreview(data, path: file.path, totalByteSize: totalBytes)
                }
            }
            return ""
        }

        let base = (file.fromTreeOID?.isEmpty == false) ? file.fromTreeOID! : "HEAD"
        var paths = [file.path]
        if let oldPath = file.oldPath, !oldPath.isEmpty, oldPath != file.path {
            paths.insert(oldPath, at: 0)
        }
        if let diff = try? await Git.runString(["diff", "--no-ext-diff", base, "--"] + paths, in: repoURL) {
            return truncatePreview(diff)
        }
        return ""
    }

    private static func formatAddedBlobPreview(_ data: Data, path: String, totalByteSize: Int? = nil) -> String {
        let reportedBytes = totalByteSize ?? data.count
        guard !data.contains(0), let text = String(data: data.prefix(128 * 1024), encoding: .utf8) else {
            return L("Binary file added (\(reportedBytes) bytes)", "新增二进制文件（\(reportedBytes) 字节）")
        }
        let bodyLines = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(250).map { "+\($0)" }
        return (["--- /dev/null", "+++ b/\(path)"] + bodyLines).joined(separator: "\n")
    }

    private static func truncatePreview(_ raw: String) -> String {
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count <= 320 {
            return raw
        }
        return lines.prefix(320).joined(separator: "\n") + "\n… (\(lines.count - 320) more lines)"
    }
}

private struct RollbackFileRowView: View {
    let file: TurnChangedFile
    let isHighlighted: Bool
    let canInspect: Bool
    let onTap: () -> Void

    @State private var isHovering = false

    private var statusColor: Color {
        switch file.statusCode.uppercased() {
        case "A": return .difAdded
        case "D": return .difRemoved
        case "R": return Color(nsColor: Palette.status(.renamed))
        default: return .difAccent
        }
    }

    private var fileName: String {
        URL(fileURLWithPath: file.path).lastPathComponent
    }

    private var directoryPath: String {
        let dir = (file.path as NSString).deletingLastPathComponent
        return dir.isEmpty ? "" : dir
    }

    var body: some View {
        Button {
            onTap()
        } label: {
            HStack(spacing: 8) {
                Text(file.statusCode.uppercased())
                    .font(.code(10, weight: .bold))
                    .foregroundStyle(statusColor)
                    .frame(width: 18, height: 18)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(statusColor.opacity(0.14))
                    )

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(fileName)
                            .font(.code(11.5, weight: .semibold))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)

                        if file.isUntracked {
                            Text(L("New", "新建"))
                                .font(.ui(size: 9, weight: .semibold))
                                .foregroundStyle(Color.difAdded)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.difAdded.opacity(0.14)))
                        }
                    }

                    if let oldPath = file.oldPath, !oldPath.isEmpty {
                        Text("\(oldPath) → \(file.path)")
                            .font(.code(10))
                            .foregroundStyle(Color.difText3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if !directoryPath.isEmpty {
                        Text(directoryPath)
                            .font(.code(10))
                            .foregroundStyle(Color.difText3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 4) {
                    if file.additions > 0 {
                        Text("+\(file.additions)")
                            .font(.code(10, weight: .semibold))
                            .foregroundStyle(Color.difAdded)
                    }
                    if file.deletions > 0 {
                        Text("-\(file.deletions)")
                            .font(.code(10, weight: .semibold))
                            .foregroundStyle(Color.difRemoved)
                    }
                }

                if canInspect {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.ui(size: 10, weight: .medium))
                        Text(L("Preview", "预览"))
                            .font(.ui(size: 10, weight: .medium))
                    }
                    .foregroundStyle(isHovering || isHighlighted ? Color.difAccent : Color.difText3)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(isHovering || isHighlighted ? Color.difAccent.opacity(0.14) : Color.difChip.opacity(0.65))
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHighlighted ? Color.difSelection.opacity(0.45) : (isHovering ? Color.difHover : Color.difWindow.opacity(0.55)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isHighlighted ? Color.difAccent.opacity(0.45) : Color.clear, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canInspect)
        .onHover { hovering in
            isHovering = hovering
        }
        .difHelp(canInspect ? L("Inspect diff for \(file.path)", "查看 \(file.path) 的 Diff 变更") : file.path)
    }
}
