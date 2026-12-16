import AppKit
import SwiftUI

/// Presentation target binding a skill extraction failure detail to the window that owns its sheet.
struct SkillExtractionErrorSheetPresentation: Identifiable, Equatable, Hashable, Sendable {
    var detail: SkillExtractionErrorDetail
    var presentInDetachedWindow: Bool

    var id: UUID { detail.id }
}

/// Modal sheet displaying diagnostic details when automatic skill extraction fails.
struct SkillExtractionErrorDetailSheet: View {
    @Environment(\.dismiss) private var dismiss

    let detail: SkillExtractionErrorDetail

    @State private var didCopyDetails = false
    @State private var copyFeedbackTask: Task<Void, Never>?
    @State private var logActionFeedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Automatic Skill Extraction Failed", "自动技能提取失败"))
                        .font(.ui(size: 15, weight: .semibold))
                        .foregroundStyle(Color.difText)
                    Text(detail.summary)
                        .font(.ui(size: 12))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(2)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                metadataRow(
                    label: L("Thread", "会话"),
                    value: detail.threadTitle.isEmpty ? detail.threadID.uuidString : detail.threadTitle
                )
                metadataRow(label: L("Phase", "出错阶段"), value: detail.failedPhase)
                metadataRow(label: L("Model", "使用模型"), value: detail.modelSummary)
                metadataRow(label: L("Log File", "日志文件"), value: detail.logFilePath)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )

            VStack(alignment: .leading, spacing: 6) {
                Text(L("Diagnostic Details", "详细错误信息"))
                    .font(.ui(size: 12, weight: .medium))
                    .foregroundStyle(Color.difText2)
                ScrollView {
                    Text(detail.detailText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color.difText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(minHeight: 180, maxHeight: 280)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }

            if let logActionFeedback {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                    Text(logActionFeedback)
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText2)
                }
            }

            HStack(spacing: 8) {
                Button {
                    revealLogFile()
                } label: {
                    Label(L("Reveal Log File", "打开日志文件"), systemImage: "doc.text.magnifyingglass")
                }
                .difHelp(L("Reveal skill-extraction.log in Finder", "在 Finder 中显示技能提取日志文件"))

                Button {
                    copyDetails()
                } label: {
                    Label(
                        didCopyDetails ? L("Copied", "已复制") : L("Copy Details", "复制详情"),
                        systemImage: didCopyDetails ? "checkmark" : "doc.on.doc"
                    )
                }
                .difHelp(L("Copy full diagnostic details to clipboard", "复制完整错误详情到剪贴板"))

                Spacer()

                Button(L("Close", "关闭")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 560)
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    private func copyDetails() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(detail.detailText, forType: .string)
        didCopyDetails = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            didCopyDetails = false
        }
    }

    private func revealLogFile() {
        let fm = FileManager.default
        let fileURL = URL(fileURLWithPath: detail.logFilePath)
        let dirURL = fileURL.deletingLastPathComponent()
        if fm.fileExists(atPath: fileURL.path) {
            logActionFeedback = nil
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            return
        }
        if fm.fileExists(atPath: dirURL.path) {
            logActionFeedback = L(
                "Log file has not been written yet; opened the log directory instead.",
                "日志文件尚未生成，已打开日志目录。"
            )
            NSWorkspace.shared.open(dirURL)
            return
        }
        logActionFeedback = L(
            "Log file and directory do not exist yet (disk logging may have failed or been blocked).",
            "日志文件与目录尚不存在（可能尚未写入或目录权限受限）。"
        )
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.ui(size: 11.5, weight: .medium))
                .foregroundStyle(Color.difText2)
                .frame(width: 68, alignment: .trailing)
            Text(value)
                .font(.ui(size: 11.5))
                .foregroundStyle(Color.difText)
                .textSelection(.enabled)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }
}
