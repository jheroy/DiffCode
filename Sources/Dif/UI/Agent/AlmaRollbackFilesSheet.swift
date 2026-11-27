import SwiftUI

/// Confirmation sheet shown before restoring working-tree files to a turn's pre-turn checkpoint.
struct AlmaRollbackFilesSheet: View {
    let turnNumber: Int
    let files: [TurnChangedFile]
    var onOpenFileDiff: ((TurnChangedFile) -> Void)? = nil
    let onConfirm: (_ rollbackConversationToo: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var rollbackConversationToo = false
    @State private var openedFileID: String?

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
                    Text(L("Confirm File Rollback", "确认回滚文件"))
                        .font(.ui(size: 14, weight: .semibold))
                        .foregroundStyle(Color.difText)

                    Text(
                        L(
                            "Restore \(files.count) changed files to the checkpoint before Turn #\(turnNumber) (+\(totalAdditions) -\(totalDeletions)). Click any file to inspect its diff first.",
                            "将第 \(turnNumber) 轮修改的 \(files.count) 个文件恢复到此轮开始前的检查点（+\(totalAdditions) -\(totalDeletions)）。点击任意文件可先查看 Diff。"
                        )
                    )
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(files) { file in
                        RollbackFileRowView(
                            file: file,
                            isHighlighted: openedFileID == file.id,
                            canOpenDiff: onOpenFileDiff != nil,
                            onTap: {
                                openedFileID = file.id
                                onOpenFileDiff?(file)
                            }
                        )
                    }
                }
                .padding(8)
            }
            .frame(minHeight: 130, maxHeight: 260)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.difPanel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.difHairline, lineWidth: 0.75)
            )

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

                Button {
                    onConfirm(rollbackConversationToo)
                    dismiss()
                } label: {
                    Text(L("Confirm Rollback Files", "确认回滚文件"))
                        .font(.ui(size: 12, weight: .semibold))
                        .foregroundStyle(Color.difRemoved)
                        .padding(.horizontal, 14)
                        .frame(height: UI.s(28))
                        .liquidGlassControl(.destructive, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(width: 520)
        .background(Color.difWindow)
    }
}

private struct RollbackFileRowView: View {
    let file: TurnChangedFile
    let isHighlighted: Bool
    let canOpenDiff: Bool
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

                if canOpenDiff {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.ui(size: 10, weight: .medium))
                        Text(L("Diff", "Diff"))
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
        .disabled(!canOpenDiff)
        .onHover { hovering in
            isHovering = hovering
        }
        .help(file.path)
    }
}
