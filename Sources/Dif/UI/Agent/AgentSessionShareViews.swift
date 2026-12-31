import AppKit
import SwiftUI

// MARK: - Toolbar Button + Popover

struct AgentSessionShareToolbarButton: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord
    var compact: Bool = true

    @State private var showPopover = false

    private var activeShare: SessionShareRecord? {
        guard let share = viewModel.sessionSharesByThreadID[thread.id], share.isUsable() else {
            return nil
        }
        return share
    }

    private var pendingMessages: [SessionShareGuestMessage] {
        viewModel.pendingGuestMessagesByThreadID[thread.id] ?? []
    }

    private var pendingApprovalCount: Int {
        pendingMessages.filter { $0.status == .pendingApproval }.count
    }

    var body: some View {
        let isShared = activeShare != nil
        let hasPending = pendingApprovalCount > 0

        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                if isShared {
                    Circle()
                        .fill(hasPending ? Color.orange : Color.difAdded)
                        .frame(width: 6, height: 6)
                }
                Image(systemName: isShared ? "person.2.wave.2.fill" : "square.and.arrow.up")
                    .font(.ui(size: 10.5, weight: .medium))
                if !compact || isShared || hasPending {
                    if hasPending {
                        Text("\(pendingApprovalCount)")
                            .font(.code(10, weight: .bold))
                    } else if let share = activeShare {
                        if !share.visitors.isEmpty {
                            Text("\(share.visitors.count)")
                                .font(.code(10, weight: .semibold))
                        } else if !compact {
                            Text(L("Shared", "共享中"))
                                .font(.ui(size: 10.5, weight: .medium))
                        }
                    } else if !compact {
                        Text(L("Share", "共享"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                }
            }
            .foregroundStyle(
                hasPending ? Color.orange : (isShared ? Color.difAdded : Color.difText2)
            )
            .padding(.horizontal, (compact && !isShared && !hasPending) ? 0 : 7)
            .frame(minWidth: UI.s(22), minHeight: UI.s(22), maxHeight: UI.s(22))
            .liquidGlassControl(hasPending || isShared ? .accent : .neutral, in: Capsule())
        }
        .buttonStyle(.plain)
        .difHelp(
            hasPending
                ? L("\(pendingApprovalCount) shared guest message(s) awaiting confirmation", "有 \(pendingApprovalCount) 条共享访客消息待确认")
                : (isShared
                    ? L("LAN Session Share Active — click to manage link", "局域网会话共享中 — 点击管理链接")
                    : L("Share Thread on LAN", "局域网共享当前会话"))
        )
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            AgentSessionSharePopover(
                viewModel: viewModel,
                settings: Settings.shared,
                thread: thread,
                isPresented: $showPopover
            )
            .nativePopoverContent()
        }
        .onAppear {
            consumeRequestedSharePopoverIfNeeded()
        }
        .onChange(of: viewModel.requestedSharePopoverThreadID) { _, _ in
            consumeRequestedSharePopoverIfNeeded()
        }
        .onChange(of: thread.id) { _, _ in
            if showPopover && viewModel.requestedSharePopoverThreadID != thread.id {
                showPopover = false
            }
            consumeRequestedSharePopoverIfNeeded()
        }
    }

    private func consumeRequestedSharePopoverIfNeeded() {
        guard viewModel.requestedSharePopoverThreadID == thread.id else { return }
        viewModel.requestedSharePopoverThreadID = nil
        showPopover = true
    }
}

// MARK: - Share Management Popover

struct AgentSessionSharePopover: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    @Bindable var settings: Settings
    let thread: AgentThreadRecord
    @Binding var isPresented: Bool

    @State private var expiryPreset: SessionShareExpiryPreset = .twentyFourHours
    @State private var enableRiskCheck: Bool = false
    @State private var riskModelSelection: ModelSelection? = nil
    @State private var selectedEndpointIndex: Int = 0
    @State private var copiedLink: Bool = false
    @State private var showQRCode: Bool = false

    private var activeShare: SessionShareRecord? {
        guard let share = viewModel.sessionSharesByThreadID[thread.id], share.isUsable() else {
            return nil
        }
        return share
    }

    private var lanBaseURLs: [(label: String, url: String)] {
        var list: [(String, String)] = []
        let lanEndpoints = viewModel.connectEndpoints.filter { $0.kind != "relay" }
        for ep in lanEndpoints {
            list.append((ep.label, ep.baseURL.absoluteString))
        }
        if list.isEmpty && viewModel.isConnectRunning {
            let port = viewModel.connectServerPort > 0 ? viewModel.connectServerPort : UInt16(max(0, settings.connectPort))
            if port > 0 {
                list.append((L("Localhost", "本机地址"), "http://127.0.0.1:\(port)"))
            }
        }
        return list
    }

    private func currentShareURL(for share: SessionShareRecord) -> String? {
        let urls = lanBaseURLs
        guard !urls.isEmpty else { return nil }
        let idx = min(max(0, selectedEndpointIndex), urls.count - 1)
        return share.shareURLString(baseURL: urls[idx].url)
    }

    private func syncDraftFromCurrent() {
        if let share = activeShare {
            expiryPreset = share.expiryPreset
            enableRiskCheck = share.enableRiskCheck
            riskModelSelection = share.riskCheckModelSelection
        } else {
            expiryPreset = SessionShareExpiryPreset.fromRaw(settings.sessionShareDefaultExpiryRaw)
            enableRiskCheck = settings.sessionShareRiskCheckEnabled
            riskModelSelection = settings.sessionShareRiskModelSelection
        }
    }

    var body: some View {
        let share = activeShare
        let fallbackModel = riskModelSelection
            ?? settings.sessionShareRiskModelSelection
            ?? thread.modelSelection

        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: share != nil ? "person.2.wave.2.fill" : "network")
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(share != nil ? Color.difAdded : Color.difAccent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("LAN Session Share", "局域网会话共享"))
                        .font(.ui(size: 13, weight: .semibold))
                        .foregroundStyle(Color.difText)
                    Text(L("Accessible only on your local network. Replies to guests skip notifications.",
                           "仅限局域网内访问；回复访客消息时自动静默，不发推送。"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                }
                Spacer(minLength: 4)
                if let share {
                    Text(share.expiresAt == nil ? L("Permanent", "永久") : share.expiryPreset.shortLabel)
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(share.expiresAt == nil ? Color.difAdded : Color.difAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill((share.expiresAt == nil ? Color.difAdded : Color.difAccent).opacity(0.14)))
                }
            }

            Divider()

            // Active Link Display
            if let share {
                VStack(alignment: .leading, spacing: 8) {
                    if lanBaseURLs.count > 1 {
                        HStack(spacing: 6) {
                            Text(L("Network", "局域网地址"))
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText2)
                            Spacer()
                            Picker("", selection: $selectedEndpointIndex) {
                                ForEach(Array(lanBaseURLs.enumerated()), id: \.offset) { idx, item in
                                    Text(item.label).tag(idx)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .controlSize(.small)
                        }
                    }

                    if let urlStr = currentShareURL(for: share) {
                        HStack(spacing: 6) {
                            Text(urlStr)
                                .font(.code(11))
                                .foregroundStyle(Color.difText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difChip))
                                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(urlStr, forType: .string)
                                copiedLink = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                    copiedLink = false
                                }
                            } label: {
                                Label(
                                    copiedLink ? L("Copied", "已复制") : L("Copy", "复制"),
                                    systemImage: copiedLink ? "checkmark" : "doc.on.doc"
                                )
                                .font(.ui(size: 11, weight: .semibold))
                                .foregroundStyle(copiedLink ? Color.difAdded : Color.difAccent)
                                .padding(.horizontal, 9)
                                .frame(height: UI.s(26))
                                .liquidGlassControl(.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)

                            Button {
                                showQRCode.toggle()
                            } label: {
                                Image(systemName: "qrcode")
                                    .font(.ui(size: 12))
                                    .foregroundStyle(showQRCode ? Color.difAccent : Color.difText2)
                                    .frame(width: UI.s(26), height: UI.s(26))
                                    .liquidGlassControl(showQRCode ? .accent : .neutral, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Show / Hide QR Code", "显示或隐藏扫码二维码"))
                        }

                        if showQRCode, let qrImage = ConnectQRCodeGenerator.makeQRCodeImage(for: urlStr, dimension: 148) {
                            HStack {
                                Spacer()
                                Image(nsImage: qrImage)
                                    .interpolation(.none)
                                    .resizable()
                                    .frame(width: 140, height: 140)
                                    .padding(8)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white))
                                Spacer()
                            }
                        }
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L("Starting local network server…", "正在启动局域网服务…"))
                                .font(.ui(size: 11.5))
                                .foregroundStyle(Color.difText2)
                        }
                    }

                    // Expiry & visitors meta
                    HStack(spacing: 10) {
                        if let exp = share.expiresAt {
                            Label(
                                L("Expires \(exp.formatted(date: .abbreviated, time: .shortened))",
                                  "到期：\(exp.formatted(date: .abbreviated, time: .shortened))"),
                                systemImage: "clock"
                            )
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                        } else {
                            Label(L("Never expires (survives restart)", "永久有效（重启应用后仍有效）"), systemImage: "infinity")
                                .font(.ui(size: 10.5))
                                .foregroundStyle(Color.difAdded)
                        }
                        Spacer()
                        if !share.visitors.isEmpty {
                            Text(L("\(share.visitors.count) joined", "已加入 \(share.visitors.count) 人"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.difText2)
                        }
                    }

                    if !share.visitors.isEmpty {
                        let names = share.visitors.suffix(6).map(\.name).joined(separator: "、")
                        Text(L("Guests: \(names)", "访客：\(names)"))
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Divider()
            }

            // Configuration Controls
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(L("Link Expiration", "链接有效期"))
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                    Spacer()
                    Picker("", selection: $expiryPreset) {
                        ForEach(SessionShareExpiryPreset.allCases) { preset in
                            Text(preset.displayLabel).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 5) {
                    let dailyResetBinding = Binding<Bool>(
                        get: {
                            viewModel.thread(forID: thread.id)?.dailyResetKeepFirstTurnEnabled
                                ?? thread.dailyResetKeepFirstTurnEnabled
                        },
                        set: { newValue in
                            viewModel.onSetThreadDailyResetKeepFirstTurn?(thread.id, newValue)
                        }
                    )
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L("Daily 00:00 Reset (Keep 1st Turn)", "每日 00:00 自动重置（仅保留首轮）"))
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.difText)
                            Text(L(
                                "Clears turn 2 onward at midnight when idle, keeping the first turn and share link intact.",
                                "每天 00:00 空闲时清空第 2 轮及之后内容，保留首轮对话，永久链接不变。"
                            ))
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Toggle("", isOn: dailyResetBinding)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    let currentTurnCount = viewModel.thread(forID: thread.id)?.persistedTurnCount ?? thread.persistedTurnCount
                    if currentTurnCount > 1 {
                        HStack {
                            Spacer()
                            Button {
                                viewModel.onResetThreadToFirstTurn?(thread.id)
                            } label: {
                                Label(L("Reset to First Turn Now", "立即重置为仅保留首轮"), systemImage: "clock.arrow.2.circlepath")
                                    .font(.ui(size: 10.5, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L("AI Risk Verification", "模型风险验证自动放行"))
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.difText)
                            Text(enableRiskCheck
                                 ? L("Safe guest messages send automatically; risky ones prompt you.",
                                     "无风险消息自动发送，有风险或异常时弹窗提示确认。")
                                 : L("All guest messages wait for your manual confirmation.",
                                     "关闭时，所有访客消息均需你手动点击确认后发送。"))
                                .font(.ui(size: 10.5))
                                .foregroundStyle(Color.difText3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Toggle("", isOn: $enableRiskCheck)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    if enableRiskCheck {
                        HStack(spacing: 6) {
                            Text(L("Verifier Model", "审核模型"))
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText2)
                            Spacer()
                            UnifiedProviderModelPicker(
                                selection: fallbackModel,
                                instances: viewModel.providerInstances,
                                availableModels: viewModel.availableModels,
                                availableProviders: viewModel.availableProviders,
                                style: .settingsRow,
                                showRefreshButton: false,
                                showReasoningPicker: false,
                                followDefaultTitle: L("Follow Global Share Setting", "跟随全局共享设置"),
                                isFollowingDefault: riskModelSelection == nil,
                                onSelectFollowDefault: {
                                    riskModelSelection = nil
                                },
                                fixedWidth: UI.s(210),
                                showProviderPrefixInSummary: true,
                                tooltipOverride: L("Choose AI model to check guest messages for risk", "选择用于检测访客消息风险的 AI 模型"),
                                onSelect: { updated in
                                    riskModelSelection = updated
                                },
                                onRefresh: {
                                    viewModel.onRefreshProviders?()
                                }
                            )
                        }

                        Button {
                            isPresented = false
                            viewModel.onOpenSettingsTab?(SettingsTab.agent.rawValue)
                        } label: {
                            Label(L("Customize Risk Rules Prompt in Settings…", "前往设置自定义风险审核规则提示词…"), systemImage: "slider.horizontal.3")
                                .font(.ui(size: 10.5))
                                .foregroundStyle(Color.difAccent)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()

            // Action Buttons
            if share != nil {
                HStack(spacing: 8) {
                    Button {
                        viewModel.onStopSessionShare?(thread.id)
                    } label: {
                        Text(L("Stop Sharing", "停止共享"))
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.difRemoved)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        viewModel.onStartOrUpdateSessionShare?(
                            thread.id,
                            expiryPreset,
                            enableRiskCheck,
                            riskModelSelection,
                            true
                        )
                    } label: {
                        Text(L("Reset Link", "重置链接"))
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Invalidate current link and generate a new one", "立即作废当前链接并重新生成新链接"))

                    Spacer()

                    Button {
                        viewModel.onStartOrUpdateSessionShare?(
                            thread.id,
                            expiryPreset,
                            enableRiskCheck,
                            riskModelSelection,
                            false
                        )
                    } label: {
                        Text(L("Apply", "保存设置"))
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 12)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack {
                    Text(L("Anyone on LAN with link can join with a nickname.", "局域网内拿到链接即可输入昵称加入。"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText3)
                    Spacer()
                    Button {
                        viewModel.onStartOrUpdateSessionShare?(
                            thread.id,
                            expiryPreset,
                            enableRiskCheck,
                            riskModelSelection,
                            false
                        )
                    } label: {
                        Label(L("Start LAN Share", "开启局域网共享"), systemImage: "network")
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 12)
                            .frame(height: UI.s(28))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(width: UI.s(376))
        .onAppear {
            syncDraftFromCurrent()
        }
        .onChange(of: activeShare?.id) { _, _ in
            syncDraftFromCurrent()
        }
    }
}

// MARK: - Pending Guest Messages Strip (Above Composer)

struct AgentGuestPendingMessagesStrip: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let thread: AgentThreadRecord
    var containerWidth: CGFloat? = nil

    private var messages: [SessionShareGuestMessage] {
        viewModel.pendingGuestMessagesByThreadID[thread.id] ?? []
    }

    var body: some View {
        if !messages.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.orange)
                    Text(L("Shared Guest Messages (\(messages.count))", "局域网访客待确认消息（\(messages.count)）"))
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difText)
                    Spacer()
                    Text(L("Replies won't send push notifications", "回复访客不发推送"))
                        .font(.ui(size: 10))
                        .foregroundStyle(Color.difText3)
                }

                ForEach(messages) { msg in
                    AgentGuestPendingMessageRow(viewModel: viewModel, message: msg)
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.difPanel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            )
            .padding(.horizontal, 12)
            .frame(maxWidth: containerWidth.map { min($0, 820) } ?? 820)
        }
    }
}

private struct AgentGuestPendingMessageRow: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    let message: SessionShareGuestMessage

    var body: some View {
        let isChecking = message.status == .checking
        let verdict = message.riskVerdict
        let isRiskFlagged = verdict?.isRisky == true

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(message.guestName, systemImage: "person.fill")
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.purple)
                if message.isQuestionResponse {
                    Label(L("Question Answer", "提问单回答"), systemImage: "checklist")
                        .font(.ui(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.difAccent.opacity(0.12)))
                }
                Text(message.createdAt.formatted(date: .omitted, time: .shortened))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)

                if isChecking {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text(L("Checking risk…", "模型风控审核中…"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difAccent)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.difAccent.opacity(0.12)))
                } else if isRiskFlagged {
                    Label(
                        verdict?.isFallbackError == true
                            ? L("Risk Check Fallback", "风控异常兜底")
                            : L("Risk Detected", "模型拦截风险"),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.orange.opacity(0.14)))
                } else {
                    Text(L("Manual Approval", "人工确认"))
                        .font(.ui(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.difChip))
                }

                Spacer()

                Button {
                    viewModel.onDismissGuestMessage?(message.id)
                } label: {
                    Text(L("Dismiss", "拒绝"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 9)
                        .frame(height: UI.s(22))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    viewModel.onApproveGuestMessage?(message.id)
                } label: {
                    Text(message.isQuestionResponse ? L("Submit", "允许提交") : L("Send", "允许发送"))
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(22))
                        .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if !message.text.isEmpty {
                Text(message.text)
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText)
                    .lineLimit(5)
                    .textSelection(.enabled)
            }

            if !message.attachments.isEmpty {
                HStack(spacing: 6) {
                    ForEach(message.attachments) { att in
                        if let path = att.path, let nsImg = NSImage(contentsOfFile: path) {
                            Image(nsImage: nsImg)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 48, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
                        } else {
                            Label(att.name, systemImage: "photo")
                                .font(.ui(size: 10.5))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Color.difChip))
                        }
                    }
                }
            }

            if let reason = verdict?.reason, !reason.isEmpty, isRiskFlagged {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "info.circle.fill")
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.orange)
                        .padding(.top, 1)
                    Text(reason)
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.difChip.opacity(0.65)))
    }
}

// MARK: - Floating Risk Confirmation Banner (Cross-Thread Prompt)

struct AgentGuestRiskAlertBanner: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    var forceShowViewButton: Bool = false

    var body: some View {
        if let alert = viewModel.activeGuestRiskAlert {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.ui(size: 16, weight: .semibold))
                    .foregroundStyle(Color.orange)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(alert.message.isQuestionResponse
                             ? (alert.message.riskVerdict?.isRisky == true
                                ? L("Risky Shared Question Answer Needs Confirmation", "检测到高风险访客提问单回答，请确认是否提交")
                                : L("Shared Question Answer Needs Confirmation", "收到访客提交的提问单回答，请确认是否提交"))
                             : (alert.message.riskVerdict?.isRisky == true
                                ? L("Risky Shared Message Needs Confirmation", "检测到有风险的访客消息，请确认是否发送")
                                : L("Shared Guest Message Needs Confirmation", "收到访客消息，请确认是否发送")))
                            .font(.ui(size: 12, weight: .semibold))
                            .foregroundStyle(Color.difText)
                        Text("· \(alert.message.guestName)")
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.purple)
                    }
                    Text(alert.message.text.isEmpty ? L("[Image attachment]", "[图片附件]") : alert.message.text)
                        .font(.ui(size: 11.5))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(2)
                    if let reason = alert.message.riskVerdict?.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.orange)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    if forceShowViewButton || viewModel.selectedThread?.id != alert.threadID {
                        Button {
                            let threadID = alert.threadID
                            if let open = viewModel.onOpenSessionAttentionAlert {
                                open(threadID)
                            } else {
                                viewModel.onSelectThread?(threadID)
                                viewModel.activeGuestRiskAlert = nil
                            }
                        } label: {
                            Text(L("View", "查看"))
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(24))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        let id = alert.message.id
                        viewModel.activeGuestRiskAlert = nil
                        viewModel.onDismissGuestMessage?(id)
                    } label: {
                        Text(L("Dismiss", "拒绝"))
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(Color.difRemoved)
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        let id = alert.message.id
                        viewModel.activeGuestRiskAlert = nil
                        viewModel.onApproveGuestMessage?(id)
                    } label: {
                        Text(alert.message.isQuestionResponse ? L("Submit Anyway", "确认提交") : L("Send Anyway", "确认发送"))
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        viewModel.activeGuestRiskAlert = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.ui(size: 10, weight: .bold))
                            .foregroundStyle(Color.difText3)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.orange.opacity(0.6), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.14), radius: 10, y: 4)
            .padding(.horizontal, 12)
            .padding(.top, 6)
        }
    }
}

// MARK: - Floating Session Attention Banner (Cross-Thread Question / Approval / Abnormal Exit)

struct AgentSessionAttentionBanner: View {
    @Bindable var viewModel: AgentWorkspaceViewModel

    var body: some View {
        if let alert = viewModel.activeSessionAttentionAlert {
            let pendingCount = viewModel.sessionAttentionAlertQueue.count
            let accentColor: Color = alert.isFailure ? Color.difRemoved : Color.orange
            let (iconName, headline): (String, String) = {
                switch alert.reason {
                case .question:
                    return ("questionmark.bubble.fill", L("Session Needs Your Input", "有会话正在向你提问，请处理"))
                case .approval:
                    return ("hand.raised.fill", L("Session Needs Your Approval", "有会话需要你审批，请处理"))
                case .abnormalExit:
                    return ("exclamationmark.triangle.fill", L("Session Exited Abnormally", "有会话异常退出且未能恢复，请处理"))
                }
            }()

            HStack(alignment: .center, spacing: 10) {
                Image(systemName: iconName)
                    .font(.ui(size: 16, weight: .semibold))
                    .foregroundStyle(accentColor)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(headline)
                            .font(.ui(size: 12, weight: .semibold))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)
                        Text("· \(alert.threadTitle)")
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(accentColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if pendingCount > 1 {
                            Text(L("+\(pendingCount - 1) more", "另有 \(pendingCount - 1) 个"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.difChip))
                        }
                    }
                    if !alert.detail.isEmpty {
                        Text(alert.detail)
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difText2)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    Button {
                        let threadID = alert.threadID
                        if let open = viewModel.onOpenSessionAttentionAlert {
                            open(threadID)
                        } else {
                            viewModel.sessionAttentionAlertQueue.clear(threadID: threadID)
                            viewModel.selectThreadForUI(threadID)
                        }
                    } label: {
                        Text(L("Handle", "前往处理"))
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        viewModel.sessionAttentionAlertQueue.dismiss(alertID: alert.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.ui(size: 10, weight: .bold))
                            .foregroundStyle(Color.difText3)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Dismiss", "关闭提示"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(accentColor.opacity(0.6), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.14), radius: 10, y: 4)
            .padding(.horizontal, 12)
            .padding(.top, 6)
        }
    }
}

// MARK: - Settings Section (Embedded in Agent Connect Settings)

struct AgentSessionShareSettingsSection: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    @Bindable var settings: Settings

    var body: some View {
        let currentSelection = settings.sessionShareRiskModelSelection
        let fallbackSelection = currentSelection ?? settings.defaultAgentModelSelection
        let expiryBinding = Binding<SessionShareExpiryPreset>(
            get: { SessionShareExpiryPreset.fromRaw(settings.sessionShareDefaultExpiryRaw) },
            set: { newValue in
                settings.sessionShareDefaultExpiryRaw = newValue.rawValue
                settings.save()
            }
        )

        VStack(alignment: .leading, spacing: 10) {
            AgentSettingsSectionHeader(title: L("LAN Session Share", "局域网会话共享"))

            VStack(alignment: .leading, spacing: 10) {
                Text(L("Share individual threads on your local network. Guest message replies never trigger desktop or mobile push notifications.",
                       "将单个会话共享给局域网同事查看与交流。回复访客消息时自动静默，不会触发桌面或手机推送。"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)

                AgentSettingsRow(title: L("Default link expiration", "默认链接有效期")) {
                    Picker("", selection: expiryBinding) {
                        ForEach(SessionShareExpiryPreset.allCases) { preset in
                            Text(preset.displayLabel).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: UI.s(180), alignment: .trailing)
                }

                AgentSettingsRow(title: L("Enable AI risk verification by default", "默认开启模型风险验证")) {
                    Toggle("", isOn: Binding(
                        get: { settings.sessionShareRiskCheckEnabled },
                        set: { newValue in
                            settings.sessionShareRiskCheckEnabled = newValue
                            settings.save()
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                }

                AgentSettingsRow(title: L("Default risk verifier model", "默认风险验证模型")) {
                    UnifiedProviderModelPicker(
                        selection: fallbackSelection,
                        instances: viewModel.providerInstances,
                        availableModels: viewModel.availableModels,
                        availableProviders: viewModel.availableProviders,
                        style: .settingsRow,
                        showRefreshButton: true,
                        showReasoningPicker: false,
                        followDefaultTitle: L("Follow Active Thread Model", "跟随当前会话模型"),
                        isFollowingDefault: currentSelection == nil,
                        onSelectFollowDefault: {
                            settings.sessionShareRiskModelSelection = nil
                            settings.save()
                        },
                        fixedWidth: UI.s(260),
                        showProviderPrefixInSummary: true,
                        tooltipOverride: L("Select AI model for checking shared guest messages", "选择用于检测共享访客消息风险的 AI 模型"),
                        onSelect: { updated in
                            settings.sessionShareRiskModelSelection = updated
                            settings.save()
                        },
                        onRefresh: {
                            viewModel.onRefreshProviders?()
                        }
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L("Custom risk verification rules (optional)", "自定义风险审核规则提示词（可选）"))
                            .font(.ui(size: 12))
                            .foregroundStyle(Color.difText2)
                        Spacer()
                        let hasCustom = !settings.sessionShareRiskPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Button {
                            settings.sessionShareRiskPrompt = ""
                            settings.save()
                        } label: {
                            Text(L("Reset Default", "恢复默认"))
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(hasCustom ? Color.difAccent : Color.difText3)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difChip))
                        }
                        .buttonStyle(.plain)
                        .disabled(!hasCustom)
                        .difHelp(L("Restore built-in security verification rules", "恢复内置默认风险审核规则"))
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: Binding(
                            get: { settings.sessionShareRiskPrompt },
                            set: { newValue in
                                settings.sessionShareRiskPrompt = newValue
                                settings.save()
                            }
                        ))
                        .font(.ui(size: 11.5))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .clearSharedWindowUndoOnDisappear()

                        if settings.sessionShareRiskPrompt.isEmpty {
                            Text(L("Leave empty to use built-in rules (flags file modifications, shell commands, secret/credential probing, and prompt injection; fails closed on model timeout/error).",
                                   "留空则使用内置默认规则（拦截改文件/写代码、执行危险命令、套取密码或密钥、提示词注入诱导；模型异常或超时自动保守转为人工确认）。"))
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 9)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(height: UI.s(84))
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.difHairline, lineWidth: 1)
                    )
                }
            }
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
        }
    }
}
