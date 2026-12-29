import AppKit
import CoreImage
import Foundation
import Observation
import SwiftUI

// MARK: - Shared Styling Helpers

struct AgentSettingsSectionHeader: View {
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.ui(size: 12.5, weight: .medium))
                .foregroundStyle(Color.difText)
                .fixedSize()
            Rectangle()
                .fill(Color.difHairline)
                .frame(height: 1)
        }
    }
}

struct AgentSettingsRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.ui(size: 12.5))
                .foregroundStyle(Color.difText2)
            Spacer(minLength: 8)
            content()
        }
    }
}

@MainActor
enum AgentQRCodeHelper {
    private static let sharedCIContext = CIContext()

    static func makeImage(from text: String, size: CGFloat) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = max(1, floor(size / max(1, output.extent.width)))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = sharedCIContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

private enum AgentSettingsThoughtOptions {
    static func choices(
        provider: T3ProviderKind,
        modelID: String?,
        availableModels: [ProviderModelDescriptor]
    ) -> [(value: String, label: String)] {
        let descriptor = UnifiedProviderModelPicker.resolveBaseDescriptor(
            provider: provider,
            modelID: modelID,
            availableModels: availableModels
        )
        return AgentModelDisplayHelpers.reasoningChoices(for: descriptor, provider: provider)
    }
}

private func agentSettingsHealthStatus(
    for config: ProviderInstanceConfig,
    in statuses: [ProviderHealthStatus]
) -> ProviderHealthStatus? {
    statuses.first(where: { $0.instanceID == config.id })
        ?? statuses.first(where: { $0.provider == config.kind && $0.instanceID == nil })
        ?? statuses.first(where: { $0.provider == config.kind })
}

// MARK: - Thread Auto-Title Settings Section (AI Tab)

/// Settings controls for automatic AI thread titling (`ThreadTitleService`), title model override, and custom rules.
struct ThreadTitleSettingsSection: View {
    @Bindable var settings: Settings
    @Bindable var viewModel: AgentWorkspaceViewModel

    var body: some View {
        let currentSelection = settings.threadTitleModelSelection
        let fallbackSelection = currentSelection ?? settings.defaultAgentModelSelection

        VStack(alignment: .leading, spacing: 10) {
            AgentSettingsSectionHeader(title: L("Thread Auto-Title", "会话自动标题"))

            VStack(alignment: .leading, spacing: 4) {
                AgentSettingsRow(title: L("Auto-generate thread titles", "自动生成会话标题")) {
                    Toggle("", isOn: Binding(
                        get: { settings.autoGenerateThreadTitles },
                        set: { newValue in
                            settings.autoGenerateThreadTitles = newValue
                            settings.save()
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                }
                Text(L("Generates concise 3–8 word titles for new threads using AI (or a local fallback when offline).",
                       "新建会话时自动使用 AI 生成 3–8 词的简短标题（离线时回退到本地摘要）。"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if settings.autoGenerateThreadTitles {
                AgentSettingsRow(title: L("Title model", "标题生成模型")) {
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
                            settings.threadTitleModelSelection = nil
                            settings.save()
                        },
                        fixedWidth: UI.s(260),
                        showProviderPrefixInSummary: true,
                        tooltipOverride: L("Select model used to generate thread titles", "选择用于自动生成会话标题的 AI 模型"),
                        onSelect: { updated in
                            settings.threadTitleModelSelection = updated
                            settings.save()
                        },
                        onRefresh: {
                            viewModel.onRefreshProviders?()
                        }
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L("Custom title instructions (optional)", "自定义标题规则（可选）"))
                            .font(.ui(size: 12.5))
                            .foregroundStyle(Color.difText2)
                        Spacer()
                        let hasCustom = !settings.threadTitleInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Button {
                            settings.threadTitleInstructions = ""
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
                        .difHelp(L("Restore default built-in title instructions", "恢复为系统默认的标题生成提示词"))
                    }

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: Binding(
                            get: { settings.threadTitleInstructions },
                            set: { newValue in
                                settings.threadTitleInstructions = newValue
                                settings.save()
                            }
                        ))
                        .font(.ui(size: 11.5))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .clearSharedWindowUndoOnDisappear()

                        if settings.threadTitleInstructions.isEmpty {
                            Text(L("Optional: override the default 3–8 word rules (e.g. \"Always write in Chinese, max 15 chars, focus on technical domain\").",
                                   "可选：覆盖默认 3–8 词规则（例如：「始终使用中文、不超过 15 字、突出核心模块或问题」）。"))
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 9)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(height: UI.s(72))
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.difHairline, lineWidth: 1)
                    )
                }
            }
        }
    }
}

// MARK: - Unified Agent Settings Panel

/// Comprehensive Agent configuration panel consolidating Defaults, Schedules & Heartbeat, Skills, Personas, T3 Connect/Relay/Notify, and macOS TCC Permissions.
struct AgentSettingsPanel: View {
    enum Section: String, CaseIterable, Identifiable, Hashable {
        case defaults
        case schedules
        case skills
        case personas
        case connect
        case permissions

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .defaults: return "slider.horizontal.3"
            case .schedules: return "calendar.badge.clock"
            case .skills: return "hammer"
            case .personas: return "person.crop.circle"
            case .connect: return "iphone.gen3.radiowaves.left.and.right"
            case .permissions: return "hand.raised"
            }
        }

        @MainActor var title: String {
            switch self {
            case .defaults: return L("Defaults", "默认设置")
            case .schedules: return L("Schedules", "定时任务")
            case .skills: return L("Skills", "Skills 技能")
            case .personas: return L("Personas", "人设 Personas")
            case .connect: return L("Connect & Notify", "连接与通知")
            case .permissions: return L("Permissions", "系统权限")
            }
        }
    }

    @Bindable var settings: Settings
    let store: AppStore
    @Bindable var viewModel: AgentWorkspaceViewModel

    @AppStorage("settings.agentSubSection") private var selectedSectionRaw: String = Section.defaults.rawValue
    @State private var editingCustomDefaultModelID = false

    private var activeSection: Section {
        Section(rawValue: selectedSectionRaw) ?? .defaults
    }

    var body: some View {
        HStack(spacing: 0) {
            subSectionSidebar
                .frame(width: UI.s(176))
                .background(Color.difSidebar.opacity(0.35))

            Rectangle()
                .fill(Color.difHairline)
                .frame(width: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch activeSection {
                    case .defaults:
                        defaultsSection
                    case .schedules:
                        AgentSchedulesSettingsContent(
                            viewModel: viewModel,
                            defaultModelSelection: settings.defaultAgentModelSelection
                        )
                    case .skills:
                        AgentSkillsSettingsContent(viewModel: viewModel, settings: settings)
                    case .personas:
                        AgentPersonasSettingsContent(
                            viewModel: viewModel,
                            settings: settings,
                            showDefaultControls: true
                        )
                    case .connect:
                        AgentConnectSettingsContent(
                            viewModel: viewModel,
                            settings: settings,
                            showServerStatusCard: true
                        )
                    case .permissions:
                        AgentPermissionsSettingsContent(viewModel: viewModel)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            guard !AppEnvironment.isAppStore else { return }
            store.startAgentServicesIfNeeded()
            if viewModel.availablePersonas.isEmpty || viewModel.discoveredSkills.isEmpty {
                viewModel.onReloadSkills?()
            }
            viewModel.onRefreshTCCPermissions?()
        }
    }

    // MARK: Left Sub-Section Navigation

    private var subSectionSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Section.allCases) { section in
                    let isSelected = activeSection == section
                    Button {
                        selectedSectionRaw = section.rawValue
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: section.symbol)
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(isSelected ? Color.difAccent : Color.difText2)
                                .frame(width: 16)
                            Text(section.title)
                                .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? Color.difText : Color.difText2)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            sectionBadge(for: section)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Color.difSelection.opacity(0.65) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(isSelected ? Color.difAccent.opacity(0.35) : Color.clear, lineWidth: 0.75)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Switch to \(section.title) settings", "切换到“\(section.title)”设置面板"))
                }
            }
            .padding(10)
        }
    }

    @ViewBuilder
    private func sectionBadge(for section: Section) -> some View {
        switch section {
        case .schedules where !viewModel.scheduledTasks.isEmpty:
            Text("\(viewModel.scheduledTasks.count)")
                .font(.code(9.5, weight: .semibold))
                .foregroundStyle(Color.difText3)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.difChip))
        case .connect where viewModel.isConnectRunning:
            Circle()
                .fill(Color.difAdded)
                .frame(width: 6, height: 6)
        case .permissions where hasDeniedPermission:
            Circle()
                .fill(Color.difRemoved)
                .frame(width: 6, height: 6)
        default:
            EmptyView()
        }
    }

    private var hasDeniedPermission: Bool {
        let tcc = viewModel.tccPermissions
        return tcc.screenRecording == .denied
            || tcc.accessibility == .denied
            || tcc.notifications == .denied
            || tcc.localNetwork == .denied
    }

    private func loadModelsIfMissing(for kind: T3ProviderKind) {
        guard !AppEnvironment.isAppStore else { return }
        if !viewModel.availableModels.contains(where: { $0.provider == kind }) {
            Task {
                let cwd = viewModel.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
                let config = viewModel.providerInstances.first(where: { $0.kind == kind && $0.isEnabled })
                if let models = try? await ProviderRegistry.shared.listModels(
                    for: kind,
                    config: config,
                    cwd: cwd,
                    forceRefresh: false
                ), !models.isEmpty {
                    let others = viewModel.availableModels.filter { $0.provider != kind }
                    viewModel.availableModels = others + models
                }
            }
        }
        viewModel.onRefreshProviders?()
    }

    // MARK: 1. Defaults Section

    private var defaultsSection: some View {
        let currentProvider = T3ProviderKind(rawValue: settings.defaultAgentProviderRaw) ?? .agy
        let enabledInstances = viewModel.providerInstances.filter(\.isEnabled)
        let configuredProviders: [T3ProviderKind] = {
            var seen: Set<T3ProviderKind> = []
            var list: [T3ProviderKind] = []
            for instance in enabledInstances {
                if seen.insert(instance.kind).inserted {
                    list.append(instance.kind)
                }
            }
            if !list.contains(currentProvider), viewModel.providerInstances.isEmpty {
                list.append(currentProvider)
            }
            return list
        }()
        let effectiveProvider: T3ProviderKind? = configuredProviders.contains(currentProvider)
            ? currentProvider
            : configuredProviders.first
        let activeInstancesForProvider = effectiveProvider.map { target in
            enabledInstances.filter { $0.kind == target }
        } ?? []
        let disabledIDsForProvider: Set<String> = {
            guard !activeInstancesForProvider.isEmpty else { return [] }
            // Keep model visible in defaults if ANY enabled instance of this provider keeps it enabled.
            var commonDisabled = Set(activeInstancesForProvider[0].disabledModelIDs)
            for inst in activeInstancesForProvider.dropFirst() {
                commonDisabled.formIntersection(inst.disabledModelIDs)
            }
            return commonDisabled
        }()
        let providerModels: [ProviderModelDescriptor] = if let effectiveProvider {
            AgentModelDisplayHelpers.baseModels(
                from: viewModel.availableModels.filter { $0.provider == effectiveProvider && !disabledIDsForProvider.contains($0.id) },
                selectedModelID: nil
            )
        } else {
            []
        }
        let customModelIDs = activeInstancesForProvider
            .flatMap(\.customModelIDs)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !disabledIDsForProvider.contains($0) }
        let defaultPersonaName: String = {
            if AgentPersonaDefinition.isNoneID(settings.defaultAgentPersonaID) {
                return L("No Persona (None)", "不使用人设（空人设）")
            }
            if let savedID = settings.defaultAgentPersonaID,
               let match = viewModel.availablePersonas.first(where: { $0.id == savedID }) {
                return match.name
            }
            if let builtInDefault = viewModel.availablePersonas.first(where: \.isDefault) {
                return L("Built-in (\(builtInDefault.name))", "内置默认（\(builtInDefault.name)）")
            }
            return L("Built-in Default", "内置默认")
        }()

        return VStack(alignment: .leading, spacing: 14) {
            AgentSettingsSectionHeader(title: L("New Thread Defaults", "新会话默认设置"))

            VStack(alignment: .leading, spacing: 10) {
                let effectiveInstance = effectiveProvider.flatMap { kind in
                    viewModel.providerInstances.first(where: { $0.isEnabled && $0.kind == kind })
                        ?? viewModel.providerInstances.first(where: { $0.kind == kind })
                }

                AgentSettingsRow(title: L("Default Provider", "默认 Provider")) {
                    HStack(spacing: 6) {
                        Menu {
                            if configuredProviders.isEmpty {
                                Text(L("No enabled providers (enable one in Providers)", "暂无已启用的 Provider（请先在 Provider 设置中启用）"))
                            } else {
                                ForEach(configuredProviders) { kind in
                                    let inst = viewModel.providerInstances.first(where: { $0.isEnabled && $0.kind == kind })
                                    AlignedMenuChoiceRow(
                                        title: kind.displayName,
                                        isSelected: effectiveProvider == kind
                                    ) {
                                        settings.defaultAgentProviderRaw = kind.rawValue
                                        settings.defaultAgentModelID = nil
                                        let nextChoices = AgentSettingsThoughtOptions.choices(
                                            provider: kind,
                                            modelID: nil,
                                            availableModels: viewModel.availableModels
                                        )
                                        if let curThought = settings.defaultAgentThoughtLevel,
                                           !nextChoices.contains(where: { $0.value.caseInsensitiveCompare(curThought) == .orderedSame }) {
                                            settings.defaultAgentThoughtLevel = nil
                                        }
                                        settings.save()
                                        if viewModel.selectedThread == nil {
                                            viewModel.selectedModelSelection = settings.defaultAgentModelSelection
                                        }
                                        loadModelsIfMissing(for: kind)
                                    } icon: {
                                        Image(nsImage: ProviderIconService.shared.iconNSImage(for: inst, kind: kind, size: 16))
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if let effectiveProvider {
                                    ProviderIconView(instance: effectiveInstance, kind: effectiveProvider, size: 13)
                                }
                                Text(effectiveProvider?.displayName ?? L("No enabled providers", "暂无已启用的 Provider"))
                                    .font(.ui(size: 11.5))
                                    .foregroundStyle(effectiveProvider == nil ? Color.difText3 : Color.difText)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.ui(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                            }
                            .padding(.horizontal, 9)
                            .frame(width: UI.s(236), height: UI.s(24))
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
                        }
                        .menuStyle(.borderlessButton)
                        .difHelp(L("Choose default AI provider for new threads", "选择新建会话默认使用的 AI Provider"))

                        IconButton(
                            symbol: "arrow.clockwise",
                            help: L("Refresh models", "刷新模型"),
                            size: 11.5
                        ) {
                            viewModel.onRefreshProviders?()
                        }
                    }
                }

                AgentSettingsRow(title: L("Default Model", "默认模型")) {
                    let resolvedKind = effectiveProvider ?? .agy
                    let defaultSel = ModelSelection(
                        provider: resolvedKind,
                        instanceID: effectiveInstance?.id,
                        modelID: settings.defaultAgentModelID,
                        reasoningEffort: settings.defaultAgentThoughtLevel
                    )
                    let displayLabel = AgentModelDisplayHelpers.resolvedModelDisplayName(
                        for: defaultSel,
                        instance: effectiveInstance,
                        availableModels: viewModel.availableModels
                    ) ?? L("Provider Default", "Provider 默认")

                    HStack(spacing: 6) {
                        if editingCustomDefaultModelID {
                            TextField(
                                L("Provider default", "使用 Provider 默认"),
                                text: Binding(
                                    get: { settings.defaultAgentModelID ?? "" },
                                    set: { raw in
                                        settings.defaultAgentModelID = ProviderInstanceConfig.nonEmpty(raw)
                                        settings.save()
                                        if viewModel.selectedThread == nil {
                                            viewModel.selectedModelSelection = settings.defaultAgentModelSelection
                                        }
                                    }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.code(11))
                            .frame(width: UI.s(204))
                            .onSubmit {
                                editingCustomDefaultModelID = false
                            }

                            IconButton(
                                symbol: "checkmark",
                                help: L("Done editing model ID", "完成编辑模型 ID"),
                                size: 11
                            ) {
                                editingCustomDefaultModelID = false
                            }
                        } else {
                            Menu {
                                let instNSImage = ProviderIconService.shared.iconNSImage(for: effectiveInstance, kind: resolvedKind, size: 16)
                                AlignedMenuChoiceRow(
                                    title: L("Provider Default", "Provider 默认"),
                                    isSelected: settings.defaultAgentModelID == nil
                                ) {
                                    settings.defaultAgentModelID = nil
                                    settings.save()
                                    if viewModel.selectedThread == nil {
                                        viewModel.selectedModelSelection = settings.defaultAgentModelSelection
                                    }
                                } icon: {
                                    Image(nsImage: instNSImage)
                                }

                                if !providerModels.isEmpty || !customModelIDs.isEmpty {
                                    Divider()
                                }

                                ForEach(providerModels) { model in
                                    let label = effectiveInstance?.displayName(forModelID: model.id, defaultName: model.name) ?? model.name
                                    let isSelected = AgentModelDisplayHelpers.isModelMatch(
                                        model,
                                        selectedID: settings.defaultAgentModelID,
                                        availableModels: viewModel.availableModels
                                    )
                                    AlignedMenuChoiceRow(
                                        title: label,
                                        isSelected: isSelected
                                    ) {
                                        settings.defaultAgentModelID = model.id
                                        let nextChoices = AgentSettingsThoughtOptions.choices(
                                            provider: resolvedKind,
                                            modelID: model.id,
                                            availableModels: viewModel.availableModels
                                        )
                                        if let curThought = settings.defaultAgentThoughtLevel,
                                           !nextChoices.contains(where: { $0.value.caseInsensitiveCompare(curThought) == .orderedSame }) {
                                            settings.defaultAgentThoughtLevel = nil
                                        }
                                        settings.save()
                                        if viewModel.selectedThread == nil {
                                            viewModel.selectedModelSelection = settings.defaultAgentModelSelection
                                        }
                                    } icon: {
                                        Image(nsImage: instNSImage)
                                    }
                                }

                                ForEach(Array(Set(customModelIDs)).sorted(), id: \.self) { customID in
                                    if !providerModels.contains(where: { $0.id == customID }) {
                                        let alias = effectiveInstance?.displayName(forModelID: customID, defaultName: customID) ?? customID
                                        let rowTitle = alias == customID ? "\(customID) (\(L("custom", "自定义")))" : alias
                                        AlignedMenuChoiceRow(
                                            title: rowTitle,
                                            isSelected: settings.defaultAgentModelID == customID
                                        ) {
                                            settings.defaultAgentModelID = customID
                                            settings.save()
                                            if viewModel.selectedThread == nil {
                                                viewModel.selectedModelSelection = settings.defaultAgentModelSelection
                                            }
                                        } icon: {
                                            Image(nsImage: instNSImage)
                                        }
                                    }
                                }

                                Divider()

                                Button {
                                    editingCustomDefaultModelID = true
                                } label: {
                                    Label(L("Enter Custom Model ID…", "手动输入模型 ID…"), systemImage: "pencil")
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    ProviderIconView(instance: effectiveInstance, kind: resolvedKind, size: 13)
                                    Text(displayLabel)
                                        .font(.ui(size: 11.5))
                                        .foregroundStyle(settings.defaultAgentModelID == nil ? Color.difText2 : Color.difText)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.ui(size: 9.5, weight: .semibold))
                                        .foregroundStyle(Color.difText3)
                                }
                                .padding(.horizontal, 9)
                                .frame(width: UI.s(204), height: UI.s(24))
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
                            }
                            .menuStyle(.borderlessButton)
                            .difHelp(L("Choose default model for new threads", "选择新建会话默认使用的模型"))

                            IconButton(
                                symbol: "pencil",
                                help: L("Enter raw model ID manually", "手动输入模型 ID"),
                                size: 11
                            ) {
                                editingCustomDefaultModelID = true
                            }
                        }
                    }
                }

                AgentSettingsRow(title: L("Default Thought Level", "默认思考深度")) {
                    let resolvedKind = effectiveProvider ?? .agy
                    let thoughtChoices = AgentSettingsThoughtOptions.choices(
                        provider: resolvedKind,
                        modelID: settings.defaultAgentModelID,
                        availableModels: viewModel.availableModels
                    )
                    if thoughtChoices.isEmpty {
                        HStack(spacing: 6) {
                            Text(L("Not configurable for this model", "当前模型无独立思考强度档位"))
                                .font(.ui(size: 11.5))
                                .foregroundStyle(Color.difText3)
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 9)
                        .frame(width: UI.s(236), height: UI.s(24))
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip.opacity(0.6)))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
                    } else {
                        let currentValidThought: String? = {
                            guard let raw = settings.defaultAgentThoughtLevel else { return nil }
                            return thoughtChoices.first(where: { $0.value.caseInsensitiveCompare(raw) == .orderedSame })?.value
                        }()
                        UnifiedReasoningEffortPicker(
                            choices: thoughtChoices,
                            currentValue: currentValidThought,
                            autoOptionTitle: L("Provider Default", "跟随模型默认"),
                            autoLabelFallback: L("Provider Default", "跟随模型默认"),
                            showIconsInMenu: false,
                            style: .settingsRow(showLeadingIcon: false, fixedWidth: UI.s(236)),
                            tooltip: L("Choose default thinking/reasoning effort", "选择默认思考深度 / 推理强度")
                        ) { selected in
                            settings.defaultAgentThoughtLevel = selected
                            settings.save()
                            if viewModel.selectedThread == nil {
                                viewModel.selectedModelSelection = settings.defaultAgentModelSelection
                            }
                        }
                    }
                }

                AgentSettingsRow(title: L("Default Persona", "默认人设")) {
                    Menu {
                        AlignedMenuChoiceRow(
                            title: L("Built-in Default", "内置默认"),
                            isSelected: settings.defaultAgentPersonaID == nil
                        ) {
                            settings.defaultAgentPersonaID = nil
                            settings.save()
                            viewModel.selectedPersonaID = viewModel.availablePersonas.first(where: \.isDefault)?.id ?? "soul-engineer"
                        } icon: {
                            Image(systemName: "sparkles")
                        }
                        AlignedMenuChoiceRow(
                            title: L("No Persona (None)", "不使用人设（空人设）"),
                            isSelected: AgentPersonaDefinition.isNoneID(settings.defaultAgentPersonaID)
                        ) {
                            settings.defaultAgentPersonaID = AgentPersonaDefinition.noneID
                            settings.save()
                            viewModel.selectedPersonaID = AgentPersonaDefinition.noneID
                        } icon: {
                            Image(systemName: "circle.dashed")
                        }
                        if !viewModel.availablePersonas.isEmpty {
                            Divider()
                        }
                        ForEach(viewModel.availablePersonas) { persona in
                            AlignedMenuChoiceRow(
                                title: persona.name,
                                isSelected: settings.defaultAgentPersonaID == persona.id
                            ) {
                                settings.defaultAgentPersonaID = persona.id
                                settings.save()
                                viewModel.selectedPersonaID = persona.id
                            } icon: {
                                Image(systemName: persona.isDefault ? "sparkles" : "person.crop.circle")
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(defaultPersonaName)
                                .font(.ui(size: 11.5))
                                .foregroundStyle(Color.difText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.ui(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.difText3)
                        }
                        .padding(.horizontal, 9)
                        .frame(width: UI.s(236), height: UI.s(24))
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
                    }
                    .menuStyle(.borderlessButton)
                    .difHelp(L("Choose default persona for new threads", "选择新建会话默认使用的 Agent 人设"))
                }
            }

            AgentSettingsSectionHeader(title: L("Workspace Layout", "工作区布局"))

            AgentSettingsRow(title: L("Preferred presentation", "默认展示模式")) {
                GlassTextSegmentedPicker(
                    options: [
                        (AgentWorkspaceLayoutMode.rightPane, L("Side Pane", "右侧栏")),
                        (.replaceViewer, L("Full Area", "主区域")),
                        (.detachedWindow, L("Window", "独立窗口")),
                    ],
                    selection: Binding(
                        get: { settings.agentLayoutMode },
                        set: { mode in
                            if let onChangeLayoutMode = viewModel.onChangeLayoutMode {
                                onChangeLayoutMode(mode)
                            } else {
                                settings.agentLayoutMode = mode
                                settings.save()
                                viewModel.layoutMode = mode
                            }
                        }
                    ),
                    fontSize: 11,
                    horizontalPadding: 8,
                    verticalPadding: 4
                )
                .frame(width: UI.s(236))
            }

            AgentSettingsRow(title: L("Thread display width", "会话显示宽度")) {
                GlassTextSegmentedPicker(
                    options: [
                        (AgentChatWidthMode.narrow, L("Narrow", "窄")),
                        (.comfortable, L("Comfortable", "舒适")),
                        (.full, L("Full", "全宽")),
                    ],
                    selection: Binding(
                        get: { settings.agentChatWidthMode },
                        set: { mode in
                            settings.agentChatWidthMode = mode
                            settings.save()
                            viewModel.chatWidthMode = mode
                            viewModel.onChangeChatWidthMode?(mode)
                        }
                    ),
                    fontSize: 11,
                    horizontalPadding: 8,
                    verticalPadding: 4
                )
                .frame(width: UI.s(236))
            }

            AgentSettingsRow(title: L("Command & file read output", "命令与文件读取输出")) {
                GlassTextSegmentedPicker(
                    options: [
                        (Settings.AgentToolDisclosureMode.minimal, L("Status Only", "仅状态行")),
                        (.collapsed, L("Collapsed", "默认折叠")),
                        (.expanded, L("Expanded", "默认展开")),
                    ],
                    selection: Binding(
                        get: { settings.agentToolDisclosureMode },
                        set: { mode in
                            settings.agentToolDisclosureMode = mode
                            settings.save()
                        }
                    ),
                    fontSize: 11,
                    horizontalPadding: 8,
                    verticalPadding: 4,
                    helps: [
                        .minimal: L(
                            "Show commands and file writes as a single status row with inputs hidden by default (click to expand), while keeping thinking blocks expanded.",
                            "隐藏输入参数，执行命令和写文件均默认显示为单行状态（可手动点开），同时思考内容保持默认展开。"
                        ),
                        .collapsed: L(
                            "Keep file reads and writes collapsed as a status row even while running; expand command and other tool inputs while running, then collapse when finished.",
                            "文件读写在执行中也保持单行折叠（可手动点开），仅命令执行与其他工具在执行中展开输入、完成后自动折叠。"
                        ),
                        .expanded: L(
                            "Expand command outputs and file reads by default.",
                            "默认展开命令输出与文件读取结果。"
                        ),
                    ]
                )
                .frame(width: UI.s(236))
            }

            Text(L("These defaults apply to newly created agent threads and scheduled tasks. Right Sidebar mode always uses Full Width. \"Status Only\" hides tool inputs behind a single expandable line while keeping thinking expanded.",
                   "上述默认设置将用于新建的 Agent 会话与未指定模型的定时任务（右侧栏模式固定使用全宽）。「仅状态行」会默认隐藏工具入参并将命令和写文件折叠为单行（可手动点开），同时保持思考内容默认展开。"))
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)

            AgentSettingsRow(title: L("Conversation display mode", "会话显示模式")) {
                GlassTextSegmentedPicker(
                    options: [
                        (Settings.AgentTimelineDisplayStyle.panels, L("Panels", "面板格式")),
                        (.text, L("Text Focused", "文字为主")),
                    ],
                    selection: Binding(
                        get: { settings.agentTimelineDisplayStyle },
                        set: { style in
                            settings.agentTimelineDisplayStyle = style
                            settings.save()
                        }
                    ),
                    fontSize: 11,
                    horizontalPadding: 8,
                    verticalPadding: 4,
                    helps: [
                        .panels: L(
                            "Shows thinking blocks, tool calls, activity bars, and subagent sessions in structured panels.",
                            "使用带背景框的面板展示思考卡片、工具调用、折叠活动条与子代理会话。"
                        ),
                        .text: L(
                            "Uses the lightweight text-focused layout with inline phase badges and vertical activity rail.",
                            "以文字流为主的轻量排版，使用内联阶段图标与竖向引导线展示过程。"
                        ),
                    ]
                )
                .frame(width: UI.s(236))
            }

            AgentSettingsRow(title: L("Card surface style", "卡片框质感")) {
                GlassTextSegmentedPicker(
                    options: [
                        (false, L("Pure Flat", "纯扁平")),
                        (true, L("Liquid Glass", "磨砂液态玻璃")),
                    ],
                    selection: Binding(
                        get: { settings.agentContentLiquidGlass },
                        set: { enabled in
                            settings.agentContentLiquidGlass = enabled
                            settings.save()
                        }
                    ),
                    fontSize: 11,
                    horizontalPadding: 8,
                    verticalPadding: 4,
                    helps: [
                        false: L(
                            "Clean solid flat cards with crisp borders and zero blur or shadow.",
                            "纯扁平实色卡片与利落细边框，无模糊与投影。"
                        ),
                        true: L(
                            "Frosted translucent Liquid Glass cards with backdrop blur, luminous rim, and subtle depth.",
                            "半透明磨砂仿液态玻璃卡片，带背景模糊、柔和高光边框与微投影。"
                        ),
                    ]
                )
                .frame(width: UI.s(236))
            }

            Text(L("Switch immediately between Formatted Panels and Text-Focused layouts, and choose Pure Flat or Frosted Liquid Glass card surfaces across web-rendered conversations (bubbles, thinking, tools, subagents, code blocks, tables, and diagrams).",
                   "可随时在「面板格式」与「文字为主」两种会话展示模式之间切换，并为网页渲染会话的各类卡片（消息气泡、思考框、工具调用、子代理、代码块、表格与图表）选择「纯扁平」或「磨砂液态玻璃」质感。"))
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)

            AgentSettingsRow(title: L("Message send animation", "消息发送动效")) {
                Menu {
                    ForEach(Settings.AgentSendAnimationStyle.allCases) { style in
                        AlignedMenuChoiceRow(
                            title: style.displayTitle,
                            isSelected: settings.agentSendAnimationStyle == style
                        ) {
                            settings.agentSendAnimationStyle = style
                            settings.save()
                        } icon: {
                            Image(systemName: style.symbolName)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: settings.agentSendAnimationStyle.symbolName)
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difAccent)
                        Text(settings.agentSendAnimationStyle.displayTitle)
                            .font(.ui(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.difText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.down")
                            .font(.ui(size: 9, weight: .semibold))
                            .foregroundStyle(Color.difText3)
                    }
                    .padding(.horizontal, 11)
                    .frame(width: UI.s(236), height: UI.s(26))
                    .background(Capsule().fill(Color.difChip))
                    .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 0.75))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            Text(settings.agentSendAnimationStyle.displayDetail)
                .font(.ui(size: 11))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)

            AgentSettingsSectionHeader(title: L("Trackpad Haptics", "触摸板触觉反馈"))

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Enable haptic feedback", "启用触觉反馈"))
                            .font(.ui(size: 12.5, weight: .medium))
                            .foregroundStyle(Color.difText)
                        Text(L("A tick for each marker you sweep across on the timeline rail", "在时间轴上划过每个标记时轻震一下"))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                    }
                    Spacer(minLength: 8)
                    Toggle("", isOn: Binding(
                        get: { settings.timelineHapticsEnabled },
                        set: { enabled in
                            settings.timelineHapticsEnabled = enabled
                            settings.save()
                            if enabled {
                                AlmaTimelineHapticEngine.Player.shared.playPreview(
                                    style: settings.timelineHapticStyle,
                                    strength: settings.timelineHapticStrength
                                )
                            }
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                if settings.timelineHapticsEnabled {
                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(height: 0.75)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Ratchet style", "棘轮方式"))
                                .font(.ui(size: 12.5, weight: .medium))
                                .foregroundStyle(Color.difText)
                            Text(hapticStyleDescription(settings.timelineHapticStyle))
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Menu {
                            ForEach(Settings.TimelineHapticStyle.allCases, id: \.self) { style in
                                Button {
                                    settings.timelineHapticStyle = style
                                    settings.save()
                                    AlmaTimelineHapticEngine.Player.shared.playPreview(
                                        style: style,
                                        strength: settings.timelineHapticStrength
                                    )
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack {
                                            Text(hapticStyleLabel(style))
                                            if settings.timelineHapticStyle == style {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                        Text(hapticStyleDescription(style))
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(hapticStyleLabel(settings.timelineHapticStyle))
                                    .font(.ui(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color.difText)
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.ui(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.difText3)
                            }
                            .padding(.horizontal, 11)
                            .frame(minWidth: UI.s(128), minHeight: UI.s(26), maxHeight: UI.s(26))
                            .background(Capsule().fill(Color.difChip))
                            .overlay(Capsule().strokeBorder(Color.difHairline, lineWidth: 0.75))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)

                    Rectangle()
                        .fill(Color.difHairline)
                        .frame(height: 0.75)

                    HStack(spacing: 12) {
                        Text(L("Strength", "强度"))
                            .font(.ui(size: 12.5, weight: .medium))
                            .foregroundStyle(Color.difText)
                        Spacer(minLength: 8)
                        GlassTextSegmentedPicker(
                            options: [
                                (Settings.TimelineHapticStrength.weak, L("Light", "轻")),
                                (.medium, L("Medium", "中")),
                                (.strong, L("Strong", "重")),
                            ],
                            selection: Binding(
                                get: { settings.timelineHapticStrength },
                                set: { strength in
                                    settings.timelineHapticStrength = strength
                                    settings.save()
                                    AlmaTimelineHapticEngine.Player.shared.playPreview(
                                        style: settings.timelineHapticStyle,
                                        strength: strength
                                    )
                                }
                            ),
                            fontSize: 11,
                            horizontalPadding: 11,
                            verticalPadding: 4
                        )
                        .frame(width: UI.s(132))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))

            if settings.timelineHapticsEnabled {
                Text(L("Changes play a preview — keep a finger resting on the trackpad to feel it (Force Touch trackpads only).",
                       "更改设置时会自动预览触感，请将手指轻放在触摸板上感受（仅限 Force Touch 触摸板）。"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func hapticStyleLabel(_ style: Settings.TimelineHapticStyle) -> String {
        switch style {
        case .edc: return L("EDC", "EDC 机械")
        case .single: return L("Single", "单齿")
        case .double: return L("Double", "双齿")
        case .engage: return L("Engage", "咬合")
        case .triple: return L("Triple", "三连")
        case .soft: return L("Soft", "磁吸")
        }
    }

    private func hapticStyleDescription(_ style: Settings.TimelineHapticStyle) -> String {
        switch style {
        case .edc:
            return L("Velocity-adaptive: deep detents when slow, fine teeth when fast, end stops at the edges",
                     "速度自适应：慢扫深咬合、快扫细密齿、两端有挡块")
        case .single:
            return L("One crisp click per notch", "每格一声干脆的哒")
        case .double:
            return L("A click with a lighter rebound", "主响后带一声轻回弹")
        case .engage:
            return L("A light catch, then the snap", "先轻咬合，再重落扣")
        case .triple:
            return L("Two light taps rolling into the click", "两声轻点滚入一声重响")
        case .soft:
            return L("The system's subtle alignment pulse", "系统原生的轻微对齐脉冲")
        }
    }
}

// MARK: - Shared Agent Settings & Sheet Content Views

/// Shared Schedules & Heartbeat management content reused by both `AgentSettingsPanel` and `SchedulesAndSkillsSheet`.
struct AgentSchedulesSettingsContent: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    var defaultModelSelection: ModelSelection

    @State private var createDraft = ScheduledTaskDraft()
    @State private var hasInitializedCreateDefaults = false
    @State private var editingTaskID: UUID?
    @State private var editingDraft = ScheduledTaskDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            AgentSettingsSectionHeader(title: L("Create Scheduled Task / Heartbeat", "新建定时任务 / Heartbeat"))

            ScheduledTaskEditorForm(
                draft: $createDraft,
                viewModel: viewModel,
                defaultModelSelection: defaultModelSelection,
                isEditing: false,
                onCancel: nil,
                onSubmit: createScheduledTask
            )
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 1))

            AgentSettingsSectionHeader(
                title: L("Configured Tasks (\(viewModel.scheduledTasks.count))", "已配置任务 (\(viewModel.scheduledTasks.count))")
            )

            if viewModel.scheduledTasks.isEmpty {
                Text(L("No scheduled tasks configured yet.", "暂无定时任务。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                ForEach(viewModel.scheduledTasks) { task in
                    if editingTaskID == task.id {
                        VStack(alignment: .leading, spacing: 9) {
                            HStack(spacing: 8) {
                                Toggle("", isOn: $editingDraft.isEnabled)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                Text(L("Editing “\(task.name)”", "正在编辑“\(task.name)”"))
                                    .font(.ui(size: 12, weight: .semibold))
                                    .foregroundStyle(Color.difAccent)
                                Spacer()
                            }

                            ScheduledTaskEditorForm(
                                draft: $editingDraft,
                                viewModel: viewModel,
                                defaultModelSelection: defaultModelSelection,
                                isEditing: true,
                                onCancel: { editingTaskID = nil },
                                onSubmit: { saveEditedTask(task) }
                            )
                        }
                        .padding(11)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.difPanel))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.difAccent.opacity(0.45), lineWidth: 1))
                    } else {
                        configuredTaskRow(task)
                    }
                }
            }
        }
        .onAppear {
            initializeCreateDefaultsIfNeeded()
        }
        .task {
            if viewModel.availableModels.isEmpty || viewModel.providerInstances.isEmpty {
                viewModel.onRefreshProviders?()
            }
        }
        .onChange(of: viewModel.scheduledTasks) { _, newTasks in
            if let editingTaskID, !newTasks.contains(where: { $0.id == editingTaskID }) {
                self.editingTaskID = nil
            }
        }
    }

    @ViewBuilder
    private func configuredTaskRow(_ task: ScheduledTaskRecord) -> some View {
        let projectMeta = projectBadgeMetadata(for: task.repoRootPath)
        let modelMeta = modelBadgeMetadata(for: task.modelSelection)
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { task.isEnabled },
                set: { viewModel.onToggleScheduledTask?(task.id, $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(task.name)
                        .font(.ui(size: 12, weight: .semibold))
                    Text(task.kind.rawValue)
                        .font(.code(9.5, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.difChip))
                    if task.isHeartbeat {
                        Text("HEARTBEAT")
                            .font(.code(9, weight: .bold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difSelection.opacity(0.6)))
                    }
                }

                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Image(systemName: projectMeta.iconName)
                            .font(.ui(size: 9))
                        Text(projectMeta.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(.ui(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.difChip))
                    .help(projectMeta.helpText)

                    HStack(spacing: 3.5) {
                        if let sel = task.modelSelection {
                            ProviderIconView(instance: modelMeta.instance, kind: sel.provider, size: 10)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.ui(size: 9))
                        }
                        Text(modelMeta.title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .font(.ui(size: 9.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.difChip))
                    .help(modelMeta.helpText)
                }

                Text(task.prompt)
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText2)
                    .lineLimit(2)
                HStack(spacing: 10) {
                    if let next = task.nextRunAt {
                        Text(L("Next: \(next.formatted(date: .abbreviated, time: .shortened))",
                               "下次: \(next.formatted(date: .abbreviated, time: .shortened))"))
                    }
                    if let status = task.lastStatus {
                        Text(L("Last: \(status)", "上次: \(status)"))
                    }
                }
                .font(.code(9.5))
                .foregroundStyle(Color.difText3)
                if let lastError = task.lastError, !lastError.isEmpty {
                    Text(lastError)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difRemoved)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            Button {
                viewModel.onStartTask?(task)
            } label: {
                Label(L("Run Now", "立即执行"), systemImage: "play.fill")
                    .font(.ui(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("Trigger this scheduled task now", "立即执行一次该定时任务"))

            Button {
                editingDraft = ScheduledTaskDraft(task: task)
                editingTaskID = task.id
            } label: {
                Image(systemName: "pencil")
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(Color.difText2)
                    .frame(width: UI.s(22), height: UI.s(22))
            }
            .buttonStyle(.plain)
            .help(L("Edit task", "编辑任务"))

            Button {
                if editingTaskID == task.id {
                    editingTaskID = nil
                }
                viewModel.onDeleteScheduledTask?(task.id)
            } label: {
                Image(systemName: "trash")
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difRemoved)
                    .frame(width: UI.s(22), height: UI.s(22))
            }
            .buttonStyle(.plain)
            .help(L("Delete task", "删除任务"))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
    }

    private func initializeCreateDefaultsIfNeeded() {
        guard !hasInitializedCreateDefaults else { return }
        hasInitializedCreateDefaults = true
        createDraft.repoRootPath = defaultCreateRepoRootPath()
        createDraft.modelSelection = defaultModelSelection
    }

    private func defaultCreateRepoRootPath() -> String? {
        if let thread = viewModel.selectedThread {
            if thread.projectID == nil && thread.repoRootPath == nil {
                return nil
            }
            return ScheduledTaskDraft.normalizedRepoRootPath(thread.worktreePath ?? thread.repoRootPath)
                ?? viewModel.activeRepoOrWorktreeRoot
        }
        if let draft = viewModel.activeDraft {
            if draft.projectID == nil && draft.repoRootPath == nil {
                return nil
            }
            return ScheduledTaskDraft.normalizedRepoRootPath(draft.worktreePath ?? draft.repoRootPath)
                ?? viewModel.activeRepoOrWorktreeRoot
        }
        return viewModel.activeRepoOrWorktreeRoot
    }

    private func projectBadgeMetadata(for repoRootPath: String?) -> (title: String, iconName: String, helpText: String) {
        guard let normalized = ScheduledTaskDraft.normalizedRepoRootPath(repoRootPath),
              let targetKey = ScheduledTaskDraft.canonicalPathKey(normalized) else {
            return (
                L("No Project", "无项目会话"),
                "bubble.left.and.text.bubble.right",
                L("Runs in a standalone session without a project", "在无项目自由会话中执行")
            )
        }
        if let matched = viewModel.projectsSnapshot.first(where: { ScheduledTaskDraft.canonicalPathKey($0.path) == targetKey }) {
            if matched.isWorktree,
               let parentID = matched.parentID,
               let parent = viewModel.projectsSnapshot.first(where: { $0.id == parentID }) {
                return ("\(parent.name) / \(matched.name)", "folder", matched.path)
            }
            return (matched.name, "folder", matched.path)
        }
        let folderName = (normalized as NSString).lastPathComponent
        return (folderName.isEmpty ? normalized : folderName, "folder", normalized)
    }

    private func modelBadgeMetadata(for selection: ModelSelection?) -> (
        title: String,
        instance: ProviderInstanceConfig?,
        helpText: String
    ) {
        guard let selection else {
            return (
                L("Default Model", "跟随全局默认"),
                nil,
                L("Uses the current global Agent default provider, model, and reasoning effort", "运行时跟随全局 Agent 默认 Provider、模型与推理强度")
            )
        }
        let instance: ProviderInstanceConfig? = {
            if let instanceID = selection.instanceID,
               let exact = viewModel.providerInstances.first(where: { $0.id == instanceID && $0.kind == selection.provider }) {
                return exact
            }
            return viewModel.providerInstances.first(where: { $0.isEnabled && $0.kind == selection.provider })
                ?? viewModel.providerInstances.first(where: { $0.kind == selection.provider })
        }()
        let providerLabel = instance?.label ?? selection.provider.displayName
        let modelLabel = AgentModelDisplayHelpers.resolvedModelDisplayName(
            for: selection,
            instance: instance,
            availableModels: viewModel.availableModels
        ) ?? L("Default", "默认")
        let descriptor = UnifiedProviderModelPicker.resolveBaseDescriptor(
            provider: selection.provider,
            modelID: selection.modelID,
            availableModels: viewModel.availableModels
        )
        let effortRaw = AgentModelDisplayHelpers.resolvedReasoningEffort(for: selection, descriptor: descriptor)
        let effortLabel = effortRaw.map { AgentModelDisplayHelpers.friendlyReasoningLabel($0) }
        let title = effortLabel.map { "\(providerLabel) · \(modelLabel) · \($0)" }
            ?? "\(providerLabel) · \(modelLabel)"
        return (title, instance, title)
    }

    private func createScheduledTask() {
        guard let record = createDraft.buildRecord(updating: nil) else { return }
        viewModel.onSaveScheduledTask?(record)
        let preservedProject = createDraft.repoRootPath
        let preservedModel = createDraft.modelSelection
        createDraft = ScheduledTaskDraft(
            defaultRepoRootPath: preservedProject,
            defaultModelSelection: preservedModel
        )
    }

    private func saveEditedTask(_ existing: ScheduledTaskRecord) {
        guard let updated = editingDraft.buildRecord(updating: existing) else { return }
        viewModel.onSaveScheduledTask?(updated)
        editingTaskID = nil
    }
}

/// Shared form fields for creating or editing a `ScheduledTaskRecord`.
private struct ScheduledTaskEditorForm: View {
    @Binding var draft: ScheduledTaskDraft
    @Bindable var viewModel: AgentWorkspaceViewModel
    var defaultModelSelection: ModelSelection
    var isEditing: Bool
    var onCancel: (() -> Void)?
    var onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                TextField(L("Task name", "任务名称"), text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 11.5))

                Picker("", selection: $draft.kind) {
                    Text(L("Interval", "间隔")).tag(ScheduleKind.interval)
                    Text(L("Fixed Time", "每日定时")).tag(ScheduleKind.fixedTime)
                    Text(L("Once", "单次")).tag(ScheduleKind.once)
                    Text(L("Cron", "Cron")).tag(ScheduleKind.cron)
                }
                .labelsHidden()
                .frame(width: UI.s(118))
            }

            HStack(spacing: 8) {
                switch draft.kind {
                case .interval:
                    TextField(L("Minutes", "分钟"), text: $draft.intervalMinutes)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(78))
                    Text(L("min", "分钟"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText2)
                case .fixedTime:
                    TextField("HH:mm", text: $draft.fixedTimeHHMM)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(82))
                case .once:
                    DatePicker("", selection: $draft.onceDate)
                        .labelsHidden()
                case .cron:
                    TextField("0 9 * * 1-5", text: $draft.cronExpression)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                }

                Spacer(minLength: 4)

                Picker("", selection: $draft.threadMode) {
                    Text(L("New Thread", "新建会话")).tag(ScheduleThreadMode.newThread)
                    Text(L("Continue", "继续会话")).tag(ScheduleThreadMode.continueThread)
                    Text(L("Fresh Session", "全新 Session")).tag(ScheduleThreadMode.freshSession)
                }
                .labelsHidden()
                .frame(width: UI.s(126))

                Picker("", selection: $draft.runtimeMode) {
                    Text(L("Read Only", "只读")).tag(RuntimeMode.readOnly)
                    Text(L("Approvals", "需审批")).tag(RuntimeMode.approvalRequired)
                    Text(L("Auto-Edit", "自动编辑")).tag(RuntimeMode.autoAcceptEdits)
                    Text(L("Full Access", "完全权限")).tag(RuntimeMode.fullAccess)
                }
                .labelsHidden()
                .frame(width: UI.s(116))
            }

            HStack(spacing: 8) {
                Text(L("Target Project", "执行项目"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)

                ScheduledTaskProjectMenu(
                    selectedRepoRootPath: $draft.repoRootPath,
                    projects: viewModel.projectsSnapshot
                )
            }

            HStack(spacing: 8) {
                Text(L("Model & Effort", "模型与推理"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)

                UnifiedProviderModelPicker(
                    selection: draft.modelSelection ?? defaultModelSelection,
                    instances: viewModel.providerInstances,
                    availableModels: viewModel.availableModels,
                    availableProviders: viewModel.availableProviders,
                    style: .settingsRow,
                    showRefreshButton: true,
                    showReasoningPicker: true,
                    followDefaultTitle: L("Follow Agent Default", "跟随全局默认设置"),
                    isFollowingDefault: draft.modelSelection == nil,
                    onSelectFollowDefault: {
                        draft.modelSelection = nil
                    },
                    showProviderPrefixInSummary: true,
                    tooltipOverride: L(
                        "Choose AI provider, model, and reasoning effort for this scheduled task",
                        "选择该定时任务使用的 Provider、模型与推理强度"
                    ),
                    onSelect: { updated in
                        draft.modelSelection = updated
                    },
                    onRefresh: {
                        viewModel.onRefreshProviders?()
                    }
                )

                Spacer(minLength: 0)
            }

            TextField(
                L("Agent prompt or heartbeat instruction…", "输入定期执行的 Agent 指令…"),
                text: $draft.prompt,
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .font(.ui(size: 11.5))
            .lineLimit(2...5)

            if let validationError = draft.scheduleValidationMessage {
                Text(validationError)
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difRemoved)
            }

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle(
                        L("Heartbeat (silent when HEARTBEAT_OK)", "Heartbeat 静默巡检（返回 HEARTBEAT_OK 时免打扰）"),
                        isOn: $draft.isHeartbeat
                    )
                    .font(.ui(size: 11))

                    Text(L(
                        "When enabled, if the Agent replies with HEARTBEAT_OK, the run is recorded as heartbeat-ok and desktop/mobile notifications are suppressed. You are only alerted when an issue or other output is returned.",
                        "开启后，如果 Agent 回复中包含 HEARTBEAT_OK，本次运行会记为 heartbeat-ok 并跳过桌面与手机通知；仅在发现异常或输出其他内容时才提醒你，适合定期巡检任务。"
                    ))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if isEditing, let onCancel {
                        Button(action: onCancel) {
                            Text(L("Cancel", "取消"))
                                .font(.ui(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(25))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Button(action: onSubmit) {
                        Label(
                            isEditing ? L("Save", "保存") : L("Add Schedule", "添加任务"),
                            systemImage: isEditing ? "checkmark" : "plus"
                        )
                        .font(.ui(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 11)
                        .frame(height: UI.s(25))
                        .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!draft.canSubmit)
                    .difHelp(
                        isEditing
                            ? L("Save changes to this scheduled task", "保存对该定时任务的修改")
                            : L("Create scheduled task or heartbeat", "创建新的定时任务或 Heartbeat")
                    )
                }
            }
        }
    }
}

/// Project / No-Project dropdown selector used in scheduled task creation and editing.
private struct ScheduledTaskProjectMenu: View {
    @Binding var selectedRepoRootPath: String?
    var projects: [WorkspaceProjectItem]

    private var selectedKey: String? {
        ScheduledTaskDraft.canonicalPathKey(selectedRepoRootPath)
    }

    private var matchedProject: WorkspaceProjectItem? {
        guard let selectedKey else { return nil }
        return projects.first { ScheduledTaskDraft.canonicalPathKey($0.path) == selectedKey }
    }

    private var rootProjects: [WorkspaceProjectItem] {
        let roots = projects.filter { !$0.isWorktree }
        return roots.isEmpty ? projects : roots
    }

    private var orphanWorktrees: [WorkspaceProjectItem] {
        let rootIDs = Set(rootProjects.map(\.id))
        return projects.filter { item in
            item.isWorktree && (item.parentID.map { !rootIDs.contains($0) } ?? true)
        }
    }

    private var currentDisplayTitle: String {
        guard let raw = ScheduledTaskDraft.normalizedRepoRootPath(selectedRepoRootPath) else {
            return L("No Project (General Chat)", "无项目会话（自由对话）")
        }
        if let matched = matchedProject {
            let branchSuffix = matched.branch.isEmpty ? "" : " · \(matched.branch)"
            if matched.isWorktree,
               let parentID = matched.parentID,
               let parent = projects.first(where: { $0.id == parentID }) {
                return "\(parent.name) / \(matched.name)\(branchSuffix)"
            }
            return "\(matched.name)\(branchSuffix)"
        }
        let folderName = (raw as NSString).lastPathComponent
        return "\(folderName.isEmpty ? raw : folderName) (\(L("Unopened", "未打开")))"
    }

    @ViewBuilder
    private var currentDisplayIcon: some View {
        if selectedKey == nil {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.ui(size: 11, weight: .medium))
                .foregroundStyle(Color.difText2)
        } else if let matched = matchedProject {
            Image(nsImage: EntityIconUtils.projectMenuNSImage(
                name: matched.name,
                repoPath: matched.path,
                customIconData: matched.customIconData,
                pointSize: 13
            ))
        } else {
            Image(systemName: "folder")
                .font(.ui(size: 11, weight: .medium))
                .foregroundStyle(Color.difText2)
        }
    }

    var body: some View {
        Menu {
            AlignedMenuChoiceRow(
                title: L("No Project (General Chat)", "无项目会话（自由对话）"),
                isSelected: selectedKey == nil
            ) {
                selectedRepoRootPath = nil
            } icon: {
                Image(systemName: "bubble.left.and.text.bubble.right")
            }

            if !projects.isEmpty {
                Divider()

                ForEach(rootProjects) { rootProj in
                    let children = projects.filter { $0.isWorktree && $0.parentID == rootProj.id }
                    let rootIcon = EntityIconUtils.projectMenuNSImage(
                        name: rootProj.name,
                        repoPath: rootProj.path,
                        customIconData: rootProj.customIconData,
                        pointSize: 15
                    )
                    let rootSubtitle = rootProj.branch.isEmpty ? "" : " · \(rootProj.branch)"

                    AlignedMenuChoiceRow(
                        title: "\(rootProj.name)\(rootSubtitle)",
                        isSelected: selectedKey == ScheduledTaskDraft.canonicalPathKey(rootProj.path)
                    ) {
                        selectedRepoRootPath = rootProj.path
                    } icon: {
                        Image(nsImage: rootIcon)
                    }

                    ForEach(children) { wt in
                        let wtSubtitle = wt.branch.isEmpty ? "" : " · \(wt.branch)"
                        AlignedMenuChoiceRow(
                            title: "  \(rootProj.name) / \(wt.name)\(wtSubtitle)",
                            isSelected: selectedKey == ScheduledTaskDraft.canonicalPathKey(wt.path)
                        ) {
                            selectedRepoRootPath = wt.path
                        } icon: {
                            Image(nsImage: rootIcon)
                        }
                    }
                }

                ForEach(orphanWorktrees) { wt in
                    let wtSubtitle = wt.branch.isEmpty ? "" : " · \(wt.branch)"
                    let wtIcon = EntityIconUtils.projectMenuNSImage(
                        name: wt.name,
                        repoPath: wt.path,
                        customIconData: wt.customIconData,
                        pointSize: 15
                    )
                    AlignedMenuChoiceRow(
                        title: "\(wt.name)\(wtSubtitle)",
                        isSelected: selectedKey == ScheduledTaskDraft.canonicalPathKey(wt.path)
                    ) {
                        selectedRepoRootPath = wt.path
                    } icon: {
                        Image(nsImage: wtIcon)
                    }
                }
            }

            if let raw = ScheduledTaskDraft.normalizedRepoRootPath(selectedRepoRootPath), matchedProject == nil {
                Divider()
                let folderName = (raw as NSString).lastPathComponent
                AlignedMenuChoiceRow(
                    title: "\(folderName.isEmpty ? raw : folderName) (\(L("Unopened", "未打开")))",
                    isSelected: true
                ) {
                    selectedRepoRootPath = raw
                } icon: {
                    Image(systemName: "folder")
                }
            }
        } label: {
            HStack(spacing: 6) {
                currentDisplayIcon
                Text(currentDisplayTitle)
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.ui(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.difText3)
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity)
            .frame(height: UI.s(24))
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difChip))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
        }
        .menuStyle(.borderlessButton)
        .difHelp(L(
            "Choose the project or worktree to run this task in, or select No Project for a standalone session",
            "选择该定时任务执行的项目或 Worktree，也可选择无项目会话"
        ))
    }
}

/// Settings controls for Alma-style automatic two-stage skill extraction (Stage 1 assessment + Stage 2 authoring).
struct AgentSkillExtractionSettingsSection: View {
    @Bindable var settings: Settings
    @Bindable var viewModel: AgentWorkspaceViewModel

    private func isDecisionsSelection(_ selection: ModelSelection?) -> Bool {
        guard let selection else { return false }
        if ProviderAPIWireProtocol.isDecisionsOnlyModelID(selection.modelID) {
            return true
        }
        let matchingInstance = viewModel.providerInstances.first(where: { instance in
            if let targetID = selection.instanceID {
                return instance.id == targetID && instance.kind == selection.provider
            }
            return instance.kind == selection.provider && instance.isEnabled
        }) ?? viewModel.providerInstances.first(where: { $0.kind == selection.provider })
        return matchingInstance?.resolvedAPIProtocol(forModelID: selection.modelID) == .openAIDecisions
    }

    private func storageTargetLabel(_ target: SkillExtractionStorageTarget) -> String {
        switch target {
        case .projectAgents:
            return L("Project (.agents/skills)", "当前项目（.agents/skills）")
        case .projectDiffCode:
            return L("Project (.diffcode/skills)", "当前项目（.diffcode/skills）")
        case .userAgents:
            return L("Global (~/.agents/skills)", "全局个人（~/.agents/skills）")
        }
    }

    var body: some View {
        let stage1Selection = settings.skillExtractionStage1ModelSelection
        let stage2Selection = settings.skillExtractionStage2ModelSelection
        let stage1Fallback = stage1Selection ?? settings.defaultAgentModelSelection
        let stage2Fallback = stage2Selection ?? settings.defaultAgentModelSelection
        let stage1UsesDecisions = isDecisionsSelection(stage1Selection)
        let stage2UsesDecisions = isDecisionsSelection(stage2Selection)

        VStack(alignment: .leading, spacing: 10) {
            AgentSettingsSectionHeader(title: L("Automatic Skill Extraction", "自动技能提取"))

            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    AgentSettingsRow(title: L("Enable automatic skill extraction", "开启自动技能提取")) {
                        Toggle("", isOn: Binding(
                            get: { settings.skillExtractionEnabled },
                            set: { newValue in
                                settings.skillExtractionEnabled = newValue
                                settings.save()
                            }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                    }
                    Text(L("After a completed turn with enough tool calls, analyzes whether the workflow is worth saving as a reusable project skill.",
                           "当一轮包含多次工具调用的对话完成后，在后台评估是否包含可复用的工作流并提炼为项目技能。"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if settings.skillExtractionEnabled {
                    Divider().opacity(0.4)

                    VStack(alignment: .leading, spacing: 4) {
                        AgentSettingsRow(title: L("Save destination", "保存目录")) {
                            Picker("", selection: Binding(
                                get: { settings.skillExtractionStorageTarget },
                                set: { newValue in
                                    settings.skillExtractionStorageTarget = newValue
                                    settings.save()
                                }
                            )) {
                                ForEach(SkillExtractionStorageTarget.allCases) { target in
                                    Text(storageTargetLabel(target)).tag(target)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .frame(width: UI.s(230), alignment: .trailing)
                        }
                        Text(L("Defaults to the current project's .agents/skills directory so all Agent providers and DiffCode can load it automatically.",
                               "默认以项目为单位保存到当前仓库的 .agents/skills 目录，所有 Agent 与 DiffCode 均可自动加载。"))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        AgentSettingsRow(title: L("Auto-save without confirmation", "自动保存（免确认）")) {
                            Toggle("", isOn: Binding(
                                get: { settings.skillExtractionAutoSave },
                                set: { newValue in
                                    settings.skillExtractionAutoSave = newValue
                                    settings.save()
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                        }
                        Text(settings.skillExtractionAutoSave
                             ? L("Writes SKILL.md directly after extraction and automatically rolls back if validation fails.",
                                 "提炼完成后直接写入本地技能目录并刷新；若格式校验未通过会自动回滚。")
                             : L("Shows an inline \"Suggested Skill\" preview card below the message so you can review before saving.",
                                 "在消息下方展示「建议提取技能」预览卡片，由你确认后再保存到磁盘。"))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        AgentSettingsRow(title: L("Minimum cumulative tool calls", "最低累计工具调用次数")) {
                            HStack(spacing: 6) {
                                Text("\(settings.skillExtractionMinToolCalls)")
                                    .font(.code(11.5, weight: .semibold))
                                    .foregroundStyle(Color.difText)
                                    .frame(minWidth: 26, alignment: .trailing)
                                Stepper(
                                    "",
                                    value: Binding(
                                        get: { settings.skillExtractionMinToolCalls },
                                        set: { newValue in
                                            settings.skillExtractionMinToolCalls = SkillExtractionConfiguration.clampedMinToolCalls(newValue)
                                            settings.save()
                                        }
                                    ),
                                    in: SkillExtractionConfiguration.minToolCallsRange
                                )
                                .labelsHidden()
                                .controlSize(.small)
                            }
                        }
                        Text(L("Default is 5. Re-analyzing the same thread requires exponential backoff (at least as many new tool calls as previously analyzed).",
                               "默认为 5 次。同一会话后续再次评估时采用指数退避（至少再新增与上次分析时相同数量的工具调用）。"))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider().opacity(0.4)

                    VStack(alignment: .leading, spacing: 4) {
                        AgentSettingsRow(title: L("Stage 1 model (Evaluation)", "第一阶段模型（价值评估）")) {
                            UnifiedProviderModelPicker(
                                selection: stage1Fallback,
                                instances: viewModel.providerInstances,
                                availableModels: viewModel.availableModels,
                                availableProviders: viewModel.availableProviders,
                                style: .settingsRow,
                                showRefreshButton: true,
                                showReasoningPicker: false,
                                followDefaultTitle: L("Follow Active Thread Model", "跟随当前会话模型"),
                                isFollowingDefault: stage1Selection == nil,
                                onSelectFollowDefault: {
                                    settings.skillExtractionStage1ModelSelection = nil
                                    settings.save()
                                },
                                fixedWidth: UI.s(260),
                                showProviderPrefixInSummary: true,
                                tooltipOverride: L("Select model for Stage 1 value evaluation (mercury-decide auto-routes to /v1/decisions)", "选择第一阶段价值评估模型（选择 mercury-decide 将自动走决策接口）"),
                                onSelect: { updated in
                                    settings.skillExtractionStage1ModelSelection = updated
                                    settings.save()
                                },
                                onRefresh: {
                                    viewModel.onRefreshProviders?()
                                }
                            )
                        }
                        if stage1UsesDecisions {
                            HStack(spacing: 5) {
                                Image(systemName: "bolt.shield.fill")
                                    .font(.ui(size: 10.5))
                                    .foregroundStyle(Color.difAccent)
                                Text(L("Decisions Protocol (/v1/decisions) active — uses structured classification & calibrated confidence.",
                                       "已自动走决策协议（/v1/decisions）：使用结构化分类与置信度概率进行筛选。"))
                                    .font(.ui(size: 11))
                                    .foregroundStyle(Color.difAccent)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Text(L("Judges whether the conversation is worth extracting and whether to create or update a skill. Selecting mercury-decide automatically uses /v1/decisions.",
                                   "判断对话是否值得提取为技能及新建/更新策略；若选择 mercury-decide 模型会自动走 /v1/decisions 决策接口。"))
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        AgentSettingsRow(title: L("Stage 2 model (Skill Authoring)", "第二阶段模型（技能编写）")) {
                            UnifiedProviderModelPicker(
                                selection: stage2Fallback,
                                instances: viewModel.providerInstances,
                                availableModels: viewModel.availableModels,
                                availableProviders: viewModel.availableProviders,
                                style: .settingsRow,
                                showRefreshButton: true,
                                showReasoningPicker: false,
                                followDefaultTitle: L("Follow Active Thread Model", "跟随当前会话模型"),
                                isFollowingDefault: stage2Selection == nil,
                                onSelectFollowDefault: {
                                    settings.skillExtractionStage2ModelSelection = nil
                                    settings.save()
                                },
                                fixedWidth: UI.s(260),
                                showProviderPrefixInSummary: true,
                                tooltipOverride: L("Select text model for Stage 2 SKILL.md authoring", "选择第二阶段用于编写或合并 SKILL.md 的模型"),
                                onSelect: { updated in
                                    settings.skillExtractionStage2ModelSelection = updated
                                    settings.save()
                                },
                                onRefresh: {
                                    viewModel.onRefreshProviders?()
                                }
                            )
                        }
                        if stage2UsesDecisions {
                            HStack(spacing: 5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.ui(size: 10.5))
                                    .foregroundStyle(Color.orange)
                                Text(L("Decisions-only models cannot author SKILL.md text; Stage 2 will automatically fall back to the active text model.",
                                       "决策模型无法直接生成技能文档，第二阶段运行时会自动回退到当前会话的文本模型。"))
                                    .font(.ui(size: 11))
                                    .foregroundStyle(Color.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Text(L("Distills reusable steps, commands, and pitfalls into a clean SKILL.md file (or merges into an existing project skill).",
                                   "负责剔除临时路径与试错弯路，提炼编写或合并更新完整的 SKILL.md 技能文档。"))
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
        }
    }
}

/// Shared Skills browser & toggle content reused by both `AgentSettingsPanel` and `SchedulesAndSkillsSheet`.
struct AgentSkillsSettingsContent: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    @Bindable var settings: Settings

    @State private var skillQuery = ""
    @State private var expandedSkillID: String?
    @State private var loadedSkillBodies: [String: String] = [:]

    init(viewModel: AgentWorkspaceViewModel, settings: Settings = .shared) {
        self._viewModel = Bindable(viewModel)
        self._settings = Bindable(settings)
    }

    var body: some View {
        let filtered = viewModel.discoveredSkills.filter {
            skillQuery.isEmpty
                || $0.name.localizedCaseInsensitiveContains(skillQuery)
                || $0.description.localizedCaseInsensitiveContains(skillQuery)
                || $0.skillFilePath.localizedCaseInsensitiveContains(skillQuery)
        }
        let sourceOrder: [SkillSourceKind] = [.builtIn, .workspaceLocal, .agentsDir, .claudeDir, .geminiDir, .almaDir]
        let grouped: [(source: SkillSourceKind, items: [SkillDefinition])] = sourceOrder.compactMap { source in
            let items = filtered.filter { $0.source == source }
            return items.isEmpty ? nil : (source, items)
        }

        return VStack(alignment: .leading, spacing: 14) {
            AgentSkillExtractionSettingsSection(settings: settings, viewModel: viewModel)

            HStack(spacing: 8) {
                TextField(L("Search discovered & built-in skills…", "搜索本地及内置 Skills…"), text: $skillQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 11.5))

                Button {
                    loadedSkillBodies.removeAll()
                    viewModel.onReloadSkills?()
                } label: {
                    Label(L("Reload", "重新扫描"), systemImage: "arrow.clockwise")
                        .font(.ui(size: 11, weight: .semibold))
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Rescan Skills from disk", "重新扫描本地与内置 Skills"))
            }

            if grouped.isEmpty {
                Text(L("No skills discovered.", "未发现匹配的 Skill。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                ForEach(grouped, id: \.source) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        AgentSettingsSectionHeader(title: "\(skillSourceTitle(group.source)) (\(group.items.count))")
                        ForEach(group.items) { skill in
                            skillCard(skill)
                        }
                    }
                }
            }
        }
    }

    private func skillCard(_ skill: SkillDefinition) -> some View {
        let isExpanded = expandedSkillID == skill.id
        let bodyText = skill.bodyMarkdown ?? loadedSkillBodies[skill.id]

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { skill.isEnabled },
                    set: { viewModel.onToggleSkillEnabled?(skill.id, $0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("/\(skill.name)")
                            .font(.code(11.5, weight: .semibold))
                            .foregroundStyle(Color.difText)
                        Text(skill.source.rawValue)
                            .font(.code(9.5))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difChip))
                    }
                    Text(skill.description)
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(isExpanded ? nil : 2)
                }

                Spacer(minLength: 4)

                Button {
                    if isExpanded {
                        expandedSkillID = nil
                    } else {
                        expandedSkillID = skill.id
                        if skill.bodyMarkdown == nil, loadedSkillBodies[skill.id] == nil {
                            Task {
                                if let loaded = await SkillRegistry.shared.loadBody(for: skill) {
                                    loadedSkillBodies[skill.id] = loaded
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText3)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .difHelp(isExpanded ? L("Collapse skill details", "收起 Skill 详情") : L("Expand skill details", "展开查看 Skill 详情"))
            }

            if isExpanded {
                if !skill.skillFilePath.isEmpty {
                    Text(skill.skillFilePath)
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                if let bodyText, !bodyText.isEmpty {
                    AlmaMarkdownView(markdown: bodyText, fontSize: 11.5)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difWindow.opacity(0.8)))
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
    }

    private func skillSourceTitle(_ source: SkillSourceKind) -> String {
        switch source {
        case .builtIn: return L("Built-in Skills", "内置 Skills")
        case .workspaceLocal: return L("Workspace (.diffcode / .agents)", "当前仓库")
        case .agentsDir: return "~/.agents/skills"
        case .claudeDir: return "~/.claude/skills"
        case .geminiDir: return "~/.gemini/config/skills"
        case .almaDir: return "~/.config/alma/skills"
        }
    }
}

/// Shared Personas browser & switcher content reused by both `AgentSettingsPanel` and `SchedulesAndSkillsSheet`.
struct AgentPersonasSettingsContent: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    @Bindable var settings: Settings
    var showDefaultControls: Bool = true

    @State private var personaQuery = ""
    @State private var expandedPersonaID: String?
    @State private var personaFeedback: String?

    var body: some View {
        let rawThreadPersonaID = viewModel.selectedThread?.personaID ?? viewModel.selectedPersonaID
        let activeThreadPersonaID = AgentPersonaDefinition.isNoneID(rawThreadPersonaID)
            ? AgentPersonaDefinition.noneID
            : (rawThreadPersonaID ?? viewModel.activePersona?.id)
        let configuredDefaultID = settings.defaultAgentPersonaID ?? viewModel.availablePersonas.first(where: \.isDefault)?.id
        let isNoneDefault = AgentPersonaDefinition.isNoneID(settings.defaultAgentPersonaID)
        let isNoneActive = AgentPersonaDefinition.isNoneID(activeThreadPersonaID)
        let customPersonasDir = URL(fileURLWithPath: Sandbox.realHome, isDirectory: true)
            .appendingPathComponent(".diffcode/personas", isDirectory: true)
        let noneTitle = L("No Persona (Empty)", "不使用人设（空人设）")
        let noneSummary = L(
            "Do not inject any extra persona prompt or per-turn reminder into conversations.",
            "不为会话额外注入任何预设人设提示词或每轮人设提醒。"
        )
        let matchesNoneCard = personaQuery.isEmpty
            || noneTitle.localizedCaseInsensitiveContains(personaQuery)
            || noneSummary.localizedCaseInsensitiveContains(personaQuery)
            || "none".localizedCaseInsensitiveContains(personaQuery)
            || "无人设".localizedCaseInsensitiveContains(personaQuery)
        let filtered = viewModel.availablePersonas.filter {
            personaQuery.isEmpty
                || $0.name.localizedCaseInsensitiveContains(personaQuery)
                || $0.summary.localizedCaseInsensitiveContains(personaQuery)
                || $0.promptMarkdown.localizedCaseInsensitiveContains(personaQuery)
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TextField(L("Search built-in & custom .md personas…", "搜索内置及自定义 .md 人设…"), text: $personaQuery)
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 11.5))

                Button {
                    viewModel.onReloadSkills?()
                } label: {
                    Label(L("Reload", "重新扫描"), systemImage: "arrow.clockwise")
                        .font(.ui(size: 11, weight: .semibold))
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Rescan Personas & Skills", "重新扫描人设与 Skills"))
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Custom .md personas directory", "自定义 .md 人设目录"))
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difText)
                    Text("~/.diffcode/personas/ · <repo>/.diffcode/personas/ · ~/.config/alma/SOUL.md")
                        .font(.code(9.5))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if !AppEnvironment.isAppStore {
                    Button {
                        Task {
                            do {
                                let written = try await SkillRegistry.shared.installDefaultPersonaTemplatesIfMissing(overwrite: false)
                                NSWorkspace.shared.open(customPersonasDir)
                                viewModel.onReloadSkills?()
                                personaFeedback = written.isEmpty
                                    ? L("Opened ~/.diffcode/personas/", "已打开 ~/.diffcode/personas/")
                                    : L("Created \(written.count) persona template(s)", "已创建 \(written.count) 个人设模板")
                            } catch {
                                personaFeedback = error.localizedDescription
                            }
                        }
                    } label: {
                        Label(L("Open Folder", "打开目录"), systemImage: "folder")
                            .font(.ui(size: 10.5, weight: .medium))
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(22))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Install default templates and open custom personas folder", "打开自定义人设目录并初始化默认模板"))
                }
            }
            .padding(9)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difChip.opacity(0.65)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))

            if let personaFeedback {
                Text(personaFeedback)
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difAccent)
            }

            if filtered.isEmpty && !matchesNoneCard {
                Text(L("No personas discovered.", "未发现匹配的人设。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                if matchesNoneCard {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: isNoneActive ? "circle.dashed.inset.filled" : "circle.dashed")
                            .font(.ui(size: 16))
                            .foregroundStyle(isNoneActive ? Color.difAccent : Color.difText2)
                            .padding(.top, 2)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(noneTitle)
                                    .font(.ui(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color.difText)
                                if isNoneDefault {
                                    Text(L("DEFAULT", "默认"))
                                        .font(.code(9, weight: .bold))
                                        .foregroundStyle(Color.difAccent)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.difSelection.opacity(0.6)))
                                }
                                if isNoneActive {
                                    Text(L("ACTIVE", "当前使用"))
                                        .font(.code(9, weight: .bold))
                                        .foregroundStyle(Color.difAdded)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.difAdded.opacity(0.16)))
                                }
                            }
                            Text(noneSummary)
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText2)
                        }

                        Spacer(minLength: 4)

                        HStack(spacing: 6) {
                            if showDefaultControls {
                                Button {
                                    settings.defaultAgentPersonaID = AgentPersonaDefinition.noneID
                                    settings.save()
                                    viewModel.selectedPersonaID = AgentPersonaDefinition.noneID
                                } label: {
                                    Text(isNoneDefault ? L("Default", "已默认") : L("Set Default", "设为默认"))
                                        .font(.ui(size: 10.5, weight: .medium))
                                        .foregroundStyle(isNoneDefault ? Color.difText3 : Color.difText)
                                        .padding(.horizontal, 8)
                                        .frame(height: UI.s(22))
                                        .liquidGlassControl(.neutral, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(isNoneDefault)
                                .difHelp(isNoneDefault ? L("Already the default setting", "当前已是默认设置") : L("Use no persona by default for new threads", "新建会话默认不使用人设"))
                            }

                            Button {
                                viewModel.selectedPersonaID = AgentPersonaDefinition.noneID
                                viewModel.onSetThreadPersona?(viewModel.selectedThread?.id, AgentPersonaDefinition.noneID)
                            } label: {
                                Text(isNoneActive ? L("Active", "当前使用") : (showDefaultControls ? L("Apply Thread", "应用到当前会话") : L("Use Empty", "不使用人设")))
                                    .font(.ui(size: 10.5, weight: .semibold))
                                    .foregroundStyle(isNoneActive ? Color.difAdded : Color.difAccent)
                                    .padding(.horizontal, 9)
                                    .frame(height: UI.s(22))
                                    .liquidGlassControl(isNoneActive ? .neutral : .accent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Do not inject any persona prompt for the current thread", "当前会话不注入任何人设提示词"))
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isNoneActive ? Color.difAccent.opacity(0.45) : Color.difHairline, lineWidth: isNoneActive ? 1 : 0.75)
                    )
                }

                ForEach(filtered) { persona in
                    let isDefault = (configuredDefaultID == persona.id) || (configuredDefaultID == nil && persona.isDefault)
                    let isActive = activeThreadPersonaID == persona.id
                    let isExpanded = expandedPersonaID == persona.id || filtered.count == 1
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: isActive ? "person.crop.circle.fill" : "person.crop.circle")
                                .font(.ui(size: 16))
                                .foregroundStyle(isActive ? Color.difAccent : Color.difText2)
                                .padding(.top, 2)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(persona.name)
                                        .font(.ui(size: 12.5, weight: .semibold))
                                        .foregroundStyle(Color.difText)
                                    if isDefault {
                                        Text(L("DEFAULT", "默认"))
                                            .font(.code(9, weight: .bold))
                                            .foregroundStyle(Color.difAccent)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.difSelection.opacity(0.6)))
                                    }
                                    if isActive {
                                        Text(L("ACTIVE", "当前使用"))
                                            .font(.code(9, weight: .bold))
                                            .foregroundStyle(Color.difAdded)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.difAdded.opacity(0.16)))
                                    }
                                    Text(persona.source.rawValue)
                                        .font(.code(9.5))
                                        .foregroundStyle(Color.difText2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.difChip))
                                }

                                if !persona.summary.isEmpty {
                                    Text(persona.summary)
                                        .font(.ui(size: 11))
                                        .foregroundStyle(Color.difText2)
                                }

                                if !persona.filePath.isEmpty {
                                    Text(persona.filePath)
                                        .font(.code(9.5))
                                        .foregroundStyle(Color.difText3)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }

                            Spacer(minLength: 4)

                            VStack(alignment: .trailing, spacing: 5) {
                                HStack(spacing: 6) {
                                    if showDefaultControls {
                                        Button {
                                            settings.defaultAgentPersonaID = persona.id
                                            settings.save()
                                            viewModel.selectedPersonaID = persona.id
                                        } label: {
                                            Text(isDefault ? L("Default", "已默认") : L("Set Default", "设为默认"))
                                                .font(.ui(size: 10.5, weight: .medium))
                                                .foregroundStyle(isDefault ? Color.difText3 : Color.difText)
                                                .padding(.horizontal, 8)
                                                .frame(height: UI.s(22))
                                                .liquidGlassControl(.neutral, in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(isDefault)
                                        .difHelp(isDefault ? L("Already the default persona", "当前已是默认人设") : L("Set as default persona for new threads", "设为新会话的默认人设"))
                                    }

                                    Button {
                                        viewModel.selectedPersonaID = persona.id
                                        viewModel.onSetThreadPersona?(viewModel.selectedThread?.id, persona.id)
                                    } label: {
                                        Text(isActive ? L("Active", "当前使用") : (showDefaultControls ? L("Apply Thread", "应用到当前会话") : L("Use Persona", "启用此人设")))
                                            .font(.ui(size: 10.5, weight: .semibold))
                                            .foregroundStyle(isActive ? Color.difAdded : Color.difAccent)
                                            .padding(.horizontal, 9)
                                            .frame(height: UI.s(22))
                                            .liquidGlassControl(isActive ? .neutral : .accent, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .difHelp(L("Apply this persona to the current thread", "将此人设应用到当前会话"))

                                    Button {
                                        expandedPersonaID = isExpanded ? nil : persona.id
                                    } label: {
                                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                            .font(.ui(size: 10, weight: .bold))
                                            .foregroundStyle(Color.difText3)
                                            .frame(width: 20, height: 20)
                                    }
                                    .buttonStyle(.plain)
                                    .difHelp(isExpanded ? L("Collapse persona prompt", "收起人设提示词") : L("Expand persona prompt preview", "展开预览人设提示词"))
                                }
                            }
                        }

                        if isExpanded && !persona.promptMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            AlmaMarkdownView(markdown: persona.promptMarkdown, fontSize: 11.5)
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difWindow.opacity(0.85)))
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(isActive ? Color.difAccent.opacity(0.45) : Color.difHairline, lineWidth: isActive ? 1 : 0.75)
                    )
                }
            }
        }
    }
}

/// Shared T3 Connect QR pairing, endpoints, paired devices, Cloud Relay, Smart Routing, and Direct Notify content
/// reused by both `AgentSettingsPanel` and `ConnectPairingSheet`.
struct AgentConnectSettingsContent: View {
    @Bindable var viewModel: AgentWorkspaceViewModel
    @Bindable var settings: Settings
    var showServerStatusCard: Bool = true

    @State private var selectedNotifyChannel: DirectNotifyChannel = .bark
    @State private var connectPortText: String = ""
    @State private var relayDraft: RelayConfiguration = RelayConfiguration()
    @State private var notifyDrafts: [DirectNotifyConfig] = DirectNotifyChannel.allCases.map {
        DirectNotifyConfig(channel: $0)
    }
    @State private var routingDraft: NotificationRoutingConfig = NotificationRoutingConfig()

    private func syncDrafts() {
        connectPortText = settings.connectPort > 0 ? String(settings.connectPort) : ""
        relayDraft = settings.relayConfiguration
        notifyDrafts = settings.directNotifyConfigs
        routingDraft = settings.notificationRoutingConfig
    }

    var body: some View {
        let endpoints = viewModel.connectQRInfo?.endpoints ?? viewModel.connectEndpoints
        let pendingDevices = viewModel.pairedDevices.filter { !$0.isApproved }
        let approvedDevices = viewModel.pairedDevices.filter(\.isApproved)
        let notifyIndex = notifyDrafts.firstIndex(where: { $0.channel == selectedNotifyChannel })

        return VStack(alignment: .leading, spacing: 14) {
            if showServerStatusCard {
                AgentSettingsSectionHeader(title: L("T3 Connect Server", "T3 Connect 服务"))

                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(viewModel.isConnectRunning ? Color.difAdded : Color.difText3.opacity(0.45))
                            .frame(width: 7, height: 7)
                        Text(viewModel.isConnectRunning ? L("Connect Server Active", "Connect 服务运行中") : L("Connect Server Stopped", "Connect 服务未启动"))
                            .font(.ui(size: 12, weight: .semibold))
                            .foregroundStyle(Color.difText)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { viewModel.isConnectRunning },
                            set: { viewModel.onToggleConnectServer?($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }

                    HStack(spacing: 14) {
                        Toggle(L("Auto-start on launch", "启动时自动开启"), isOn: Binding(
                            get: { settings.connectAutoStart },
                            set: { newValue in
                                settings.connectAutoStart = newValue
                                settings.save()
                            }
                        ))
                        .font(.ui(size: 11.5))

                        Spacer()

                        HStack(spacing: 6) {
                            Text(L("Port", "端口"))
                                .font(.ui(size: 11.5))
                                .foregroundStyle(Color.difText2)
                            TextField(L("Auto (0)", "自动"), text: $connectPortText)
                                .textFieldStyle(.roundedBorder)
                                .font(.code(11))
                                .frame(width: UI.s(76))
                                .onChange(of: connectPortText) { _, newValue in
                                    let digits = newValue.filter(\.isNumber)
                                    if digits != newValue {
                                        connectPortText = digits
                                    }
                                    let parsed = min(65535, max(0, Int(digits) ?? 0))
                                    if settings.connectPort != parsed {
                                        settings.connectPort = parsed
                                        settings.save()
                                    }
                                }
                        }
                    }
                }
                .padding(11)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
            }

            HStack(alignment: .top, spacing: 14) {
                Group {
                    if let qr = viewModel.connectQRInfo,
                       let image = AgentQRCodeHelper.makeImage(from: qr.pairingURL, size: 140) {
                        Image(nsImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 130, height: 130)
                            .padding(7)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white))
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "qrcode")
                                .font(.ui(size: 30, weight: .light))
                                .foregroundStyle(Color.difText3)
                            Text(L("No active QR", "暂无配对二维码"))
                                .font(.ui(size: 10.5))
                                .foregroundStyle(Color.difText3)
                        }
                        .frame(width: 144, height: 144)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.difChip))
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    SectionLabel(text: L("Pairing Code", "配对码"))
                    if let qr = viewModel.connectQRInfo {
                        HStack(spacing: 8) {
                            Text(qr.pairingCode)
                                .font(.code(15, weight: .bold))
                                .foregroundStyle(Color.difText)
                                .textSelection(.enabled)
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(qr.pairingCode, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.ui(size: 11))
                                    .foregroundStyle(Color.difText2)
                            }
                            .buttonStyle(.plain)
                            .help(L("Copy pairing code", "复制配对码"))
                        }
                        Text(L("Expires \(qr.expiresAt.formatted(date: .omitted, time: .shortened))",
                               "有效期至 \(qr.expiresAt.formatted(date: .omitted, time: .shortened))"))
                            .font(.ui(size: 11))
                            .foregroundStyle(Color.difText3)
                    } else {
                        Text(L("Generate an ephemeral QR & 12-character code to pair T3 Mobile or Web.",
                               "生成一次性配对二维码和 12 位配对码以连接 T3 Mobile / Web。"))
                            .font(.ui(size: 11.5))
                            .foregroundStyle(Color.difText2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        viewModel.onGeneratePairingQR?()
                    } label: {
                        Label(L("Generate Pairing QR", "生成配对二维码"), systemImage: "arrow.clockwise")
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 11)
                            .frame(height: UI.s(26))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Generate a new pairing QR code", "生成新的一次性配对二维码"))
                }
                Spacer(minLength: 0)
            }
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))

            AgentSettingsSectionHeader(title: L("Direct Endpoints (LAN / Tailscale / Relay)", "可达端点"))
            if endpoints.isEmpty {
                Text(L("No active Connect endpoints advertised yet.", "尚未广播任何 Connect 端点。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                ForEach(endpoints) { endpoint in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(endpoint.isReachable ? Color.difAdded : Color.difText3)
                            .frame(width: 6.5, height: 6.5)
                        Text(endpoint.label)
                            .font(.ui(size: 11.5, weight: .semibold))
                        Text(endpoint.kind.uppercased())
                            .font(.code(9.5, weight: .semibold))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.difChip))
                        Text(endpoint.wsURL.absoluteString)
                            .font(.code(10.5))
                            .foregroundStyle(Color.difText2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(endpoint.wsURL.absoluteString, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.ui(size: 10.5))
                                .foregroundStyle(Color.difText2)
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Copy endpoint WebSocket URL", "复制该端点 WebSocket URL"))
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.difPanel))
                }
            }

            AgentSettingsSectionHeader(
                title: L("Paired Devices (\(viewModel.pairedDevices.count))", "已配对设备 (\(viewModel.pairedDevices.count))")
            )
            if viewModel.pairedDevices.isEmpty {
                Text(L("No mobile or web clients paired yet.", "暂无已配对的移动端或 Web 客户端。"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText3)
            } else {
                if !pendingDevices.isEmpty {
                    SectionLabel(text: L("Pending Approval", "待批准"))
                    ForEach(pendingDevices) { device in
                        deviceRow(device)
                    }
                }
                if !approvedDevices.isEmpty {
                    SectionLabel(text: L("Approved", "已批准"))
                    ForEach(approvedDevices) { device in
                        deviceRow(device)
                    }
                }
            }

            AgentSettingsSectionHeader(title: L("Cloud Relay & Tunnel", "云端 Relay 与隧道"))
            VStack(alignment: .leading, spacing: 8) {
                let hasRelayCredential = (relayDraft.environmentCredential?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                let hasRelayURL = (relayDraft.relayURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                let isCloudLinked = hasRelayCredential && hasRelayURL

                HStack(spacing: 8) {
                    Toggle(L("Enable Relay / Remote Tunnel", "启用 Relay / 远程隧道"), isOn: $relayDraft.isEnabled)
                        .font(.ui(size: 11.5))
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isCloudLinked ? Color.difAdded : Color.difText3.opacity(0.45))
                            .frame(width: 7, height: 7)
                        Text(
                            isCloudLinked
                                ? (relayDraft.cloudUserId.map { L("Linked (\($0))", "已关联 (\($0))") } ?? L("Linked", "已关联"))
                                : L("Not Linked", "未关联账号")
                        )
                        .font(.code(10.5, weight: .medium))
                        .foregroundStyle(isCloudLinked ? Color.difAdded : Color.difText3)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.difChip))
                }

                TextField(
                    L("Relay URL (e.g. https://relay.t3.codes)", "Relay 地址（例如 https://relay.t3.codes）"),
                    text: Binding(
                        get: { relayDraft.relayURL ?? "" },
                        set: { relayDraft.relayURL = ProviderInstanceConfig.nonEmpty($0) }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.code(11))

                SecureField(
                    L("Environment Credential (auto-filled when linked from T3 Mobile)", "环境凭据 Environment Credential（手机端开启通知后自动下发）"),
                    text: Binding(
                        get: { relayDraft.environmentCredential ?? "" },
                        set: { relayDraft.environmentCredential = ProviderInstanceConfig.nonEmpty($0) }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.code(11))

                HStack(spacing: 14) {
                    Toggle(L("Publish-only", "仅发布"), isOn: $relayDraft.publishOnly)
                    Toggle(L("Publish Activity", "推送状态"), isOn: $relayDraft.publishAgentActivity)
                    Toggle(L("Use cloudflared", "使用 cloudflared"), isOn: $relayDraft.useCloudflared)
                    Spacer()
                    if isCloudLinked {
                        Button {
                            relayDraft.isEnabled = false
                            relayDraft.environmentCredential = nil
                            relayDraft.cloudUserId = nil
                            relayDraft.cloudMintPublicKey = nil
                            relayDraft.clerkAuthenticated = false
                            settings.relayConfiguration = relayDraft
                            settings.save()
                            viewModel.relayConfig = relayDraft
                            viewModel.onUpdateRelayConfig?(relayDraft)
                        } label: {
                            Text(L("Unlink", "解绑"))
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difRemoved)
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(24))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Unlink cloud relay credential", "清除当前关联的云端推送凭据"))
                    }
                    Button {
                        settings.relayConfiguration = relayDraft
                        settings.save()
                        viewModel.relayConfig = relayDraft
                        viewModel.onUpdateRelayConfig?(relayDraft)
                    } label: {
                        Text(L("Save Relay", "保存 Relay"))
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Save and apply Relay configuration", "保存并应用 Relay 中继配置"))
                }
                .font(.ui(size: 11))

                if let activeRelay = endpoints.first(where: { $0.kind == "relay" }) {
                    Text(L("Active Quick Tunnel: \(activeRelay.baseURL.absoluteString)",
                           "当前公网隧道：\(activeRelay.baseURL.absoluteString)"))
                        .font(.code(10.5))
                        .foregroundStyle(Color.difAdded)
                        .textSelection(.enabled)
                }

                Text(L("Tip: Pair with T3 Mobile over LAN/Tailscale, then enable Notifications in T3 Mobile Settings to automatically link publish-only push notifications (click-to-open thread) without running cloudflared.",
                       "提示：通过局域网 / Tailscale 配对连接手机端 T3 Mobile 后，直接在手机端「设置 → Notifications」开启通知，即可自动完成 publish-only 关联（支持任务完成/需输入时系统推送与点击直达对应会话），无需开启 cloudflared 公网隧道。"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))

            AgentSettingsSectionHeader(title: L("Smart Notification Routing", "智能推送分流"))
            NotificationRoutingSettingsCard(config: $routingDraft) { updated in
                settings.notificationRoutingConfig = updated
                settings.save()
                viewModel.notificationRoutingConfig = settings.notificationRoutingConfig
                viewModel.onUpdateNotificationRoutingConfig?(settings.notificationRoutingConfig)
            }

            AgentSettingsSectionHeader(title: L("Direct Push Notifications (Zero-Account)", "直连推送通知（免账号）"))
            GlassTextSegmentedPicker(
                options: DirectNotifyChannel.allCases.map { ($0, $0.rawValue.capitalized) },
                selection: $selectedNotifyChannel,
                fontSize: 11,
                verticalPadding: 4
            )

            if let notifyIndex {
                let configBinding = $notifyDrafts[notifyIndex]
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(L("Enabled", "启用"), isOn: configBinding.isEnabled)
                        .font(.ui(size: 11.5))

                    TextField(L("Endpoint URL", "推送 Endpoint URL"), text: configBinding.endpointURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))

                    HStack(spacing: 8) {
                        TextField(
                            L("Topic / Device Key", "Topic / 设备 Key"),
                            text: Binding(
                                get: { notifyDrafts[notifyIndex].topicOrKey ?? "" },
                                set: { notifyDrafts[notifyIndex].topicOrKey = ProviderInstanceConfig.nonEmpty($0) }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))

                        SecureField(
                            L("Bearer / Auth Token (optional)", "认证 Token（可选）"),
                            text: Binding(
                                get: { notifyDrafts[notifyIndex].authToken ?? "" },
                                set: { notifyDrafts[notifyIndex].authToken = ProviderInstanceConfig.nonEmpty($0) }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                    }

                    HStack(spacing: 12) {
                        Toggle(L("Completion", "完成"), isOn: configBinding.notifyOnCompletion)
                        Toggle(L("Failure", "失败"), isOn: configBinding.notifyOnFailure)
                        Toggle(L("Approval", "待审批"), isOn: configBinding.notifyOnApproval)
                        Spacer()
                        Button {
                            viewModel.onTestDirectNotify?(notifyDrafts[notifyIndex])
                        } label: {
                            Text(L("Test", "测试"))
                                .font(.ui(size: 11, weight: .medium))
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(23))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Send a test push notification", "发送一条测试推送消息"))

                        Button {
                            let updated = notifyDrafts[notifyIndex]
                            var allConfigs = settings.directNotifyConfigs
                            if let idx = allConfigs.firstIndex(where: { $0.channel == updated.channel }) {
                                allConfigs[idx] = updated
                            } else {
                                allConfigs.append(updated)
                            }
                            settings.directNotifyConfigs = allConfigs
                            settings.save()
                            viewModel.directNotifyConfigs = allConfigs
                            viewModel.onSaveDirectNotifyConfig?(updated)
                        } label: {
                            Text(L("Save", "保存"))
                                .font(.ui(size: 11, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(23))
                                .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Save notification channel settings", "保存当前推送渠道配置"))
                    }
                    .font(.ui(size: 11))
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
            }

            if !AppEnvironment.isAppStore {
                AgentSessionShareSettingsSection(viewModel: viewModel, settings: settings)
            }
        }
        .onAppear {
            syncDrafts()
        }
        .onChange(of: settings.relayConfigJSON) { _, _ in
            relayDraft = settings.relayConfiguration
        }
        .onChange(of: settings.directNotifyConfigsJSON) { _, _ in
            notifyDrafts = settings.directNotifyConfigs
        }
        .onChange(of: settings.notifyRouteBySystemIdle) { _, _ in
            routingDraft = settings.notificationRoutingConfig
        }
        .onChange(of: settings.notifyIdleThresholdSeconds) { _, _ in
            routingDraft = settings.notificationRoutingConfig
        }
    }

    private func deviceRow(_ device: ConnectedClientDevice) -> some View {
        HStack(spacing: 8) {
            Image(systemName: device.platform.lowercased().contains("ios") ? "iphone" : "desktopcomputer")
                .font(.ui(size: 12))
                .foregroundStyle(Color.difAccent)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.deviceName)
                        .font(.ui(size: 12, weight: .semibold))
                    Text(device.verificationCode)
                        .font(.code(10.5, weight: .bold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.difSelection.opacity(0.6)))
                }
                Text("\(device.platform) · \(device.proofKeyThumbprint.prefix(12))")
                    .font(.code(10))
                    .foregroundStyle(Color.difText3)
            }
            Spacer()
            if !device.isApproved {
                Button {
                    viewModel.onApproveDevice?(device.id, true)
                } label: {
                    Text(L("Approve", "批准"))
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAdded)
                        .padding(.horizontal, 9)
                        .frame(height: UI.s(22))
                        .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Approve pairing request for this device", "批准该设备接入"))
            } else {
                Text(L("Approved", "已批准"))
                    .font(.ui(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.difAdded)
            }

            Button {
                viewModel.onRevokeDevice?(device.id)
            } label: {
                Text(L("Revoke", "撤销"))
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(Color.difRemoved)
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.destructive, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("Revoke device access", "撤销该设备的配对授权"))
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
    }
}

/// Shared macOS TCC permissions inspector content reused by both `AgentSettingsPanel` and `SchedulesAndSkillsSheet`.
struct AgentPermissionsSettingsContent: View {
    @Bindable var viewModel: AgentWorkspaceViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                AgentSettingsSectionHeader(title: L("macOS TCC & System Permissions", "macOS TCC 与系统权限"))
                Spacer(minLength: 8)
                Button {
                    viewModel.onRefreshTCCPermissions?()
                } label: {
                    Label(L("Refresh", "刷新"), systemImage: "arrow.clockwise")
                        .font(.ui(size: 11, weight: .semibold))
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Re-check macOS TCC permission states", "重新检测 macOS 系统权限状态"))
            }

            tccRow(
                id: "screenRecording",
                symbol: "camera.viewfinder",
                title: L("Screen Recording", "屏幕录制"),
                detail: L("Needed for region screenshots & computer-use visual context.", "用于区域截图与屏幕视觉上下文捕获。"),
                state: viewModel.tccPermissions.screenRecording
            )
            tccRow(
                id: "accessibility",
                symbol: "accessibility",
                title: L("Accessibility", "辅助功能"),
                detail: L("Allows optional UI automation skills to inspect active windows.", "允许 UI 自动化技能检查当前窗口。"),
                state: viewModel.tccPermissions.accessibility
            )
            tccRow(
                id: "notifications",
                symbol: "bell.badge",
                title: L("Notifications", "系统通知"),
                detail: L("Alerts when long-running turns finish or wait for approval.", "长耗时任务完成或等待审批时发送桌面通知。"),
                state: viewModel.tccPermissions.notifications
            )
            tccRow(
                id: "localNetwork",
                symbol: "wifi",
                title: L("Local Network", "本地网络"),
                detail: L("Used by T3 Connect LAN/Tailscale listener for mobile pairing.", "供 T3 Connect 局域网/Tailscale 移动端配对使用。"),
                state: viewModel.tccPermissions.localNetwork
            )
        }
    }

    private func tccRow(
        id: String,
        symbol: String,
        title: String,
        detail: String,
        state: MacTCCPermissionStatus.State
    ) -> some View {
        let (label, color): (String, Color) = switch state {
        case .granted: (L("Granted", "已授权"), .difAdded)
        case .denied: (L("Denied", "已拒绝"), .difRemoved)
        case .notDetermined: (L("Not Determined", "未决定"), .orange)
        case .unavailable: (L("Unavailable", "不可用"), .difText3)
        }

        return HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.ui(size: 15))
                .foregroundStyle(Color.difAccent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.ui(size: 12, weight: .semibold))
                Text(detail)
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText2)
            }
            Spacer()
            Text(label)
                .font(.ui(size: 10.5, weight: .semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Capsule().fill(color.opacity(0.15)))

            Button {
                viewModel.onOpenTCCSettings?(id)
            } label: {
                Text(L("Settings…", "打开设置…"))
                    .font(.ui(size: 11, weight: .medium))
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("Open macOS Privacy & Security settings for \(title)", "打开 macOS 系统设置中的\(title)权限页"))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
    }
}

// MARK: - Dedicated Providers Multi-Instance Settings Panel

private enum AntigravityLoginPhase: Equatable {
    case idle
    case starting
    case waitingForCode(authorizationURL: String)
    case verifying
    case failed(String)
}

@Observable
@MainActor
private final class AntigravityLoginSession {
    var phase: AntigravityLoginPhase = .idle
    var codeInput = ""
    var inlineValidationError: String?
    var copiedLink = false

    @ObservationIgnored private nonisolated(unsafe) var loginTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var copyResetTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var codeContinuation: CheckedContinuation<String?, Never>?

    deinit {
        let cont = codeContinuation
        codeContinuation = nil
        cont?.resume(returning: nil)
        loginTask?.cancel()
        loginTask = nil
        copyResetTask?.cancel()
        copyResetTask = nil
    }

    var isActive: Bool {
        switch phase {
        case .starting, .waitingForCode, .verifying:
            return true
        case .idle, .failed:
            return false
        }
    }

    func start(
        config: ProviderInstanceConfig,
        onSucceeded: @escaping @MainActor () async -> Void
    ) {
        cancel(resetPhase: false)
        phase = .starting
        codeInput = ""
        inlineValidationError = nil
        copiedLink = false

        loginTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let driver = (await ProviderRegistry.shared.driver(for: .agy) as? AntigravityDriver) ?? AntigravityDriver()
                let result = try await driver.runInteractiveLogin(
                    config: config,
                    onAuthorizationURL: { [weak self] url in
                        Task { @MainActor [weak self] in
                            guard let self, self.isActive else { return }
                            self.phase = .waitingForCode(authorizationURL: url)
                            self.openAuthorizationURL(url)
                        }
                    },
                    provideAuthCode: { [weak self] in
                        guard let self else { return nil }
                        return await self.waitForSubmittedCode()
                    }
                )
                guard !Task.isCancelled else { return }
                if result.succeeded {
                    self.phase = .idle
                    self.codeInput = ""
                    self.inlineValidationError = nil
                    await onSucceeded()
                } else if self.phase != .idle {
                    let detail = result.errorMessage
                        ?? L("Sign-in did not complete. Please try again.", "登录未完成，请重试。")
                    self.phase = .failed(detail)
                }
            } catch is CancellationError {
                // Cancellation resets state explicitly in `cancel()`.
            } catch {
                guard !Task.isCancelled else { return }
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func submitCode() {
        guard case .waitingForCode(let url) = phase else { return }
        do {
            let pending = AntigravityDriver.parseAuthorizationURL(url)
            let code = try AntigravityDriver.extractAuthorizationCode(from: codeInput, pending: pending)
            inlineValidationError = nil
            phase = .verifying
            let cont = codeContinuation
            codeContinuation = nil
            cont?.resume(returning: code)
        } catch {
            inlineValidationError = error.localizedDescription
        }
    }

    func cancel(resetPhase: Bool = true) {
        let cont = codeContinuation
        codeContinuation = nil
        cont?.resume(returning: nil)
        loginTask?.cancel()
        loginTask = nil
        copyResetTask?.cancel()
        copyResetTask = nil
        if resetPhase {
            phase = .idle
            codeInput = ""
            inlineValidationError = nil
            copiedLink = false
        }
    }

    func dismissFailed() {
        if case .failed = phase {
            phase = .idle
            inlineValidationError = nil
        }
    }

    func openAuthorizationURL(_ rawURL: String) {
        guard let url = URL(string: rawURL),
              url.scheme?.lowercased() == "https" else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    func copyAuthorizationURL(_ rawURL: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawURL, forType: .string)
        copiedLink = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.copiedLink = false
        }
    }

    private func waitForSubmittedCode() async -> String? {
        if Task.isCancelled { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                if let prior = codeContinuation {
                    prior.resume(returning: nil)
                }
                codeContinuation = cont
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let cont = self.codeContinuation
                self.codeContinuation = nil
                cont?.resume(returning: nil)
            }
        }
    }
}

@Observable
@MainActor
private final class AntigravityLoginCoordinator {
    private var sessions: [String: AntigravityLoginSession] = [:]

    func existingSession(for instanceID: String) -> AntigravityLoginSession? {
        sessions[instanceID]
    }

    func session(for instanceID: String) -> AntigravityLoginSession {
        if let existing = sessions[instanceID] {
            return existing
        }
        let created = AntigravityLoginSession()
        sessions[instanceID] = created
        return created
    }

    func cancel(for instanceID: String) {
        sessions[instanceID]?.cancel()
    }

    func cancelAll() {
        for session in sessions.values {
            session.cancel()
        }
    }
}

/// Isolated local draft state for `ProvidersSettingsPanel` so editing provider or model fields
/// stays purely local until the user explicitly clicks Save or Revert.
struct ProviderSettingsDraftState: Equatable, Sendable {
    enum ValidationError: Error, Equatable, Sendable {
        case missingDraft
        case invalidEndpointURL
        case invalidWebsiteURL
        case invalidAutoCompactWindow
    }

    enum ExternalSyncAction: Equatable, Sendable {
        case none
        case select(ProviderInstanceConfig)
        case reload(ProviderInstanceConfig)
        case clear
    }

    var selectedInstanceID: String?
    var draft: ProviderInstanceConfig?
    var originalSnapshot: ProviderInstanceConfig?
    var endpointText = ""
    var websiteText = ""
    var launchArgsText = ""
    var autoCompactText = ""

    var newCustomModelID = ""
    var editingAliasModelID: String?
    var editingAliasText = ""
    var newEnvKey = ""
    var newEnvValue = ""

    var hasPendingInlineInputs: Bool {
        !newCustomModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || editingAliasModelID != nil
            || !newEnvKey.isEmpty
            || !newEnvValue.isEmpty
    }

    var isDirty: Bool {
        guard let draft, let originalSnapshot else { return false }
        let originalURL = originalSnapshot.endpointURL?.absoluteString ?? ""
        if endpointText.trimmingCharacters(in: .whitespacesAndNewlines) != originalURL {
            return true
        }
        let originalWebsite = originalSnapshot.websiteURL?.absoluteString ?? ""
        if websiteText.trimmingCharacters(in: .whitespacesAndNewlines) != originalWebsite {
            return true
        }
        let effectiveDraft = applyingPendingAliasEdit(to: draft)
        return normalizedForComparison(effectiveDraft) != normalizedForComparison(originalSnapshot)
    }

    mutating func load(from instance: ProviderInstanceConfig) {
        selectedInstanceID = instance.id
        draft = instance
        originalSnapshot = instance
        endpointText = instance.endpointURL?.absoluteString ?? ""
        websiteText = instance.websiteURL?.absoluteString ?? ""
        launchArgsText = instance.customArguments.joined(separator: " ")
        autoCompactText = instance.autoCompactWindow.map(String.init) ?? ""
        newCustomModelID = ""
        editingAliasModelID = nil
        editingAliasText = ""
        newEnvKey = ""
        newEnvValue = ""
    }

    mutating func clear() {
        selectedInstanceID = nil
        draft = nil
        originalSnapshot = nil
        endpointText = ""
        websiteText = ""
        launchArgsText = ""
        autoCompactText = ""
        newCustomModelID = ""
        editingAliasModelID = nil
        editingAliasText = ""
        newEnvKey = ""
        newEnvValue = ""
    }

    @discardableResult
    mutating func revert() -> Bool {
        guard let originalSnapshot else { return false }
        load(from: originalSnapshot)
        return true
    }

    mutating func addCustomModelID() {
        let trimmed = newCustomModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, draft != nil else { return }
        if !(draft?.customModelIDs.contains(trimmed) ?? false) {
            draft?.customModelIDs.append(trimmed)
        }
        draft?.disabledModelIDs.removeAll { $0 == trimmed }
        newCustomModelID = ""
    }

    mutating func removeCustomModelID(_ modelID: String) {
        draft?.customModelIDs.removeAll { $0 == modelID }
        draft?.disabledModelIDs.removeAll { $0 == modelID }
        if editingAliasModelID == modelID {
            editingAliasModelID = nil
            editingAliasText = ""
        }
    }

    mutating func toggleModelEnabled(modelID: String) {
        guard var updated = draft else { return }
        if let idx = updated.disabledModelIDs.firstIndex(of: modelID) {
            updated.disabledModelIDs.remove(at: idx)
        } else {
            updated.disabledModelIDs.append(modelID)
        }
        draft = updated
    }

    mutating func setAllModelsEnabled(_ enabled: Bool, allIDs: [String]) {
        guard var updated = draft else { return }
        updated.disabledModelIDs = enabled ? [] : allIDs
        draft = updated
    }

    mutating func setModelsEnabled(_ enabled: Bool, modelIDs: [String]) {
        guard var updated = draft else { return }
        let targetIDs = Set(modelIDs)
        guard !targetIDs.isEmpty else { return }
        if enabled {
            updated.disabledModelIDs.removeAll { targetIDs.contains($0) }
        } else {
            var disabled = Set(updated.disabledModelIDs)
            disabled.formUnion(targetIDs)
            updated.disabledModelIDs = Array(disabled)
        }
        draft = updated
    }

    static func matchesModelSearch(query: String, id: String, name: String, alias: String?) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { token in
            id.localizedCaseInsensitiveContains(token)
                || name.localizedCaseInsensitiveContains(token)
                || (alias?.localizedCaseInsensitiveContains(token) ?? false)
        }
    }

    mutating func beginEditingAlias(for modelID: String, currentAlias: String?) {
        editingAliasModelID = modelID
        editingAliasText = currentAlias ?? ""
    }

    mutating func cancelEditingAlias() {
        editingAliasModelID = nil
        editingAliasText = ""
    }

    mutating func setModelDisplayAlias(_ rawName: String?, forModelID modelID: String) {
        guard var updated = draft else { return }
        if let cleaned = ProviderInstanceConfig.nonEmpty(rawName) {
            updated.modelDisplayNames[modelID] = cleaned
        } else {
            updated.modelDisplayNames.removeValue(forKey: modelID)
        }
        draft = updated
        if editingAliasModelID == modelID {
            editingAliasModelID = nil
            editingAliasText = ""
        }
    }

    mutating func toggleQuotaVisibility(id: String) {
        guard var copy = draft else { return }
        if copy.hiddenQuotaItemIDs.contains(id) {
            copy.hiddenQuotaItemIDs.removeAll { $0 == id }
        } else {
            copy.hiddenQuotaItemIDs.append(id)
        }
        draft = copy
    }

    mutating func addEnvironmentVariable() {
        let key = newEnvKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, draft != nil else { return }
        draft?.environmentOverrides[key] = newEnvValue
        newEnvKey = ""
        newEnvValue = ""
    }

    func externalSyncAction(for instances: [ProviderInstanceConfig]) -> ExternalSyncAction {
        if let selectedInstanceID,
           let latest = instances.first(where: { $0.id == selectedInstanceID }) {
            guard !isDirty, !hasPendingInlineInputs else {
                return .none
            }
            if let originalSnapshot, latest == originalSnapshot {
                return .none
            }
            return .reload(latest)
        }
        if let first = instances.first {
            return .select(first)
        }
        if selectedInstanceID == nil && draft == nil && originalSnapshot == nil {
            return .none
        }
        return .clear
    }

    func validateAndPrepareForSave() -> Result<ProviderInstanceConfig, ValidationError> {
        guard let currentDraft = draft else {
            return .failure(.missingDraft)
        }
        let trimmedURL = endpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty {
            guard let parsed = URL(string: trimmedURL), parsed.scheme != nil else {
                return .failure(.invalidEndpointURL)
            }
        }
        let trimmedWebsite = websiteText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedWebsite.isEmpty, Self.normalizedWebsiteURL(from: trimmedWebsite) == nil {
            return .failure(.invalidWebsiteURL)
        }
        let effectiveDraft = applyingPendingAliasEdit(to: currentDraft)
        if effectiveDraft.kind == .claude, let window = effectiveDraft.autoCompactWindow {
            if window < 100_000 || window > 1_000_000 {
                return .failure(.invalidAutoCompactWindow)
            }
        }
        return .success(normalizedForComparison(effectiveDraft))
    }

    func normalizedForComparison(_ raw: ProviderInstanceConfig) -> ProviderInstanceConfig {
        var copy = raw
        copy.label = copy.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.label.isEmpty { copy.label = copy.kind.displayName }
        copy.executablePath = ProviderInstanceConfig.nonEmpty(copy.executablePath)
        copy.isolatedHomePath = ProviderInstanceConfig.nonEmpty(copy.isolatedHomePath)
        copy.shadowHomePath = ProviderInstanceConfig.nonEmpty(copy.shadowHomePath)
        copy.apiKey = ProviderInstanceConfig.nonEmpty(copy.apiKey)
        copy.gcpProject = ProviderInstanceConfig.nonEmpty(copy.gcpProject)
        copy.gcpLocation = ProviderInstanceConfig.nonEmpty(copy.gcpLocation)
        copy.idleCompaction = ProviderInstanceConfig.nonEmpty(copy.idleCompaction)
        copy.serverPassword = ProviderInstanceConfig.nonEmpty(copy.serverPassword)
        copy.acpSource = ProviderInstanceConfig.nonEmpty(copy.acpSource)
        copy.acpRegistryAgentID = ProviderInstanceConfig.nonEmpty(copy.acpRegistryAgentID)
        copy.acpAuthMethodID = ProviderInstanceConfig.nonEmpty(copy.acpAuthMethodID)
        copy.usageScript = ProviderInstanceConfig.nonEmpty(copy.usageScript)
        var seenCustom: Set<String> = []
        copy.customModelIDs = copy.customModelIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seenCustom.insert($0).inserted }
        copy.disabledModelIDs = Array(
            Set(copy.disabledModelIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        ).sorted()
        copy.hiddenQuotaItemIDs = Array(
            Set(copy.hiddenQuotaItemIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        ).sorted()
        var cleanAliases: [String: String] = [:]
        for (k, v) in copy.modelDisplayNames {
            if let cleaned = ProviderInstanceConfig.nonEmpty(v) {
                cleanAliases[k] = cleaned
            }
        }
        copy.modelDisplayNames = cleanAliases
        let trimmedURL = endpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWebsite = websiteText.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.id == draft?.id {
            copy.endpointURL = trimmedURL.isEmpty ? nil : (URL(string: trimmedURL) ?? copy.endpointURL)
            copy.websiteURL = trimmedWebsite.isEmpty ? nil : (Self.normalizedWebsiteURL(from: trimmedWebsite) ?? copy.websiteURL)
        }
        return copy
    }

    private func applyingPendingAliasEdit(to config: ProviderInstanceConfig) -> ProviderInstanceConfig {
        guard let modelID = editingAliasModelID else { return config }
        var copy = config
        if let cleaned = ProviderInstanceConfig.nonEmpty(editingAliasText) {
            copy.modelDisplayNames[modelID] = cleaned
        } else {
            copy.modelDisplayNames.removeValue(forKey: modelID)
        }
        return copy
    }

    static func normalizedWebsiteURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") {
            guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        guard trimmed.contains("."), !trimmed.contains(" ") else { return nil }
        guard let url = URL(string: "https://\(trimmed)"), let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}

/// Master-detail multi-instance settings panel for all 9 `T3ProviderKind` drivers, modeled after `t3code`.
struct ProvidersSettingsPanel: View {
    private struct SelectableModelRow: Identifiable {
        let id: String
        let name: String
        let isDefault: Bool
        let isCustom: Bool
        let creditMultiplier: Double?
        let promotionLabel: String?
    }

    private struct QuotaToggleRow: Identifiable {
        let id: String
        let title: String
        let brandIcon: ProviderQuotaIconBrand?
        let liveValue: String?
    }

    let store: AppStore
    @Bindable var viewModel: AgentWorkspaceViewModel

    @State private var draftState = ProviderSettingsDraftState()
    @State private var modelSearchQuery = ""

    @State private var probingInstanceIDs: Set<String> = []
    @State private var localProbedStatuses: [String: ProviderHealthStatus] = [:]
    @State private var fetchedModelsByInstance: [String: [ProviderModelDescriptor]] = [:]
    @State private var loadingModelsInstanceID: String?
    @State private var modelLoadError: String?

    @State private var acpRegistryAgents: [ACPRegistryAgent] = []
    @State private var isLoadingRegistry = false
    @State private var registryError: String?

    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    @State private var testingQuotaInstanceID: String?
    @State private var usageScriptError: String?
    @State private var agyLoginCoordinator = AntigravityLoginCoordinator()
    @State private var codebuddyAuthRegion: CodeBuddyAuthRegion = .cn
    @State private var codebuddyCredentialByInstanceID: [String: CodeBuddyOAuthCredential] = [:]
    @State private var codebuddyCheckInInFlightInstanceIDs: Set<String> = []
    @State private var codebuddyLoginInFlightID: String?
    @State private var codebuddyLoginError: String?
    @State private var codebuddyLoginPollTask: Task<Void, Never>?
    @State private var showUpdateOutputForInstanceID: Set<String> = []
    @State private var copiedUpdateCommandInstanceID: String?

    private var isDirty: Bool {
        draftState.isDirty
    }

    var body: some View {
        HStack(spacing: 0) {
            masterSidebar
                .frame(width: UI.s(214))
                .background(Color.difSidebar.opacity(0.35))

            Rectangle()
                .fill(Color.difHairline)
                .frame(width: 1)

            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await bootstrapInstancesIfNeeded()
        }
        .onDisappear {
            agyLoginCoordinator.cancelAll()
        }
        .onChange(of: viewModel.providerInstances) { _, instances in
            switch draftState.externalSyncAction(for: instances) {
            case .none:
                break
            case .reload(let latest):
                loadDraft(from: latest)
            case .select(let first):
                selectInstance(first)
            case .clear:
                draftState.clear()
            }
        }
    }

    private func bootstrapInstancesIfNeeded() async {
        guard !AppEnvironment.isAppStore else { return }
        store.startAgentServicesIfNeeded()
        if viewModel.providerInstances.isEmpty {
            let configs = await ProviderRegistry.shared.loadConfigs()
            viewModel.providerInstances = configs
            if viewModel.availableModels.isEmpty {
                let cached = await ProviderRegistry.shared.cachedModels(for: configs)
                if !cached.isEmpty {
                    viewModel.availableModels = cached
                }
            }
            if viewModel.availableProviders.isEmpty {
                viewModel.availableProviders = await ProviderRegistry.shared.probeAllHealth(
                    configs: configs,
                    includeDisabled: true
                )
            }
        } else if viewModel.availableModels.isEmpty {
            let cached = await ProviderRegistry.shared.cachedModels(for: viewModel.providerInstances)
            if !cached.isEmpty {
                viewModel.availableModels = cached
            }
        }
        if draftState.selectedInstanceID == nil, let first = viewModel.providerInstances.first {
            selectInstance(first)
        } else if let selectedInstanceID = draftState.selectedInstanceID,
                  draftState.draft == nil,
                  let match = viewModel.providerInstances.first(where: { $0.id == selectedInstanceID }) {
            selectInstance(match)
        }
    }

    // MARK: Master Sidebar

    private var updatableOutdatedInstances: [ProviderInstanceConfig] {
        viewModel.providerInstances.filter { instance in
            guard !instance.kind.isHTTPAPI else { return false }
            let status = resolvedStatus(for: instance)
            return status?.isInstalled == true
                && status?.versionAdvisory?.status == .behindLatest
                && status?.versionAdvisory?.canUpdate == true
                && !isUpdatingCLI(for: instance.id)
        }
    }

    private var hasAnyActiveCLIUpdate: Bool {
        !viewModel.updatingProviderInstanceIDs.isEmpty
            || viewModel.availableProviders.contains { $0.updateState?.status.isActive == true }
    }

    private func isUpdatingCLI(for instanceID: String) -> Bool {
        viewModel.updatingProviderInstanceIDs.contains(instanceID)
            || resolvedStatus(for: instanceID)?.updateState?.status.isActive == true
    }

    private func resolvedStatus(for instanceID: String) -> ProviderHealthStatus? {
        if let cfg = viewModel.providerInstances.first(where: { $0.id == instanceID }) {
            return resolvedStatus(for: cfg)
        }
        return localProbedStatuses[instanceID]
            ?? viewModel.availableProviders.first(where: { $0.instanceID == instanceID })
    }

    private var masterSidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L("Instances (\(viewModel.providerInstances.count))", "实例 (\(viewModel.providerInstances.count))"))
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                Spacer()
                IconButton(
                    symbol: "arrow.clockwise",
                    help: L("Probe all providers & models", "刷新所有 Provider 状态与模型"),
                    size: 11
                ) {
                    refreshAllProviders()
                }
                Menu {
                    ForEach(T3ProviderKind.allCases) { kind in
                        Button {
                            addNewInstance(kind: kind)
                        } label: {
                            Label {
                                Text(kind.displayName)
                            } icon: {
                                Image(nsImage: ProviderIconService.shared.iconNSImage(for: nil, kind: kind, size: 16))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus")
                            .font(.ui(size: 10, weight: .bold))
                        Text(L("Add", "新增"))
                            .font(.ui(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.accent, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .difHelp(L("Add provider instance", "新增 Provider 实例"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            HStack(spacing: 6) {
                Button {
                    triggerCheckAllUpdates()
                } label: {
                    HStack(spacing: 4) {
                        if viewModel.isCheckingProviderUpdates {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.5)
                                .frame(width: 10, height: 10)
                        } else {
                            Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                                .font(.ui(size: 10, weight: .semibold))
                        }
                        Text(viewModel.isCheckingProviderUpdates ? L("Checking…", "检查中…") : L("Check Updates", "检查更新"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 8)
                    .frame(height: UI.s(21))
                    .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isCheckingProviderUpdates)
                .difHelp(L("Check installed provider CLIs for newer versions", "检查所有已安装 Provider CLI 是否有新版本"))

                Spacer(minLength: 2)

                let updatable = updatableOutdatedInstances
                if !updatable.isEmpty || hasAnyActiveCLIUpdate {
                    Button {
                        triggerUpdateAllCLIs()
                    } label: {
                        HStack(spacing: 4) {
                            if hasAnyActiveCLIUpdate {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.5)
                                    .frame(width: 10, height: 10)
                            } else {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.ui(size: 10, weight: .semibold))
                            }
                            Text(hasAnyActiveCLIUpdate
                                ? L("Updating…", "更新中…")
                                : L("Update All (\(updatable.count))", "全部更新 (\(updatable.count))"))
                                .font(.ui(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 8)
                        .frame(height: UI.s(21))
                        .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(hasAnyActiveCLIUpdate || updatable.isEmpty)
                    .difHelp(L("Update all outdated provider CLIs automatically", "一键自动更新所有有新版本的 CLI"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(viewModel.providerInstances) { instance in
                        masterInstanceRow(instance)
                    }
                }
                .padding(8)
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 5) {
                Toggle(isOn: Binding(
                    get: { store.settings.enableProviderCLIUpdateChecks },
                    set: { next in
                        store.settings.enableProviderCLIUpdateChecks = next
                        store.settings.save()
                        if next {
                            triggerCheckAllUpdates()
                        }
                    }
                )) {
                    Text(L("Auto-check CLI updates", "自动检查 CLI 更新"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText2)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                Toggle(isOn: Binding(
                    get: { store.settings.autoInstallProviderCLIUpdates },
                    set: { next in
                        store.settings.autoInstallProviderCLIUpdates = next
                        store.settings.save()
                        if next {
                            triggerUpdateAllCLIs()
                        }
                    }
                )) {
                    Text(L("Auto-install updates", "自动安装 CLI 更新"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difText2)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(!store.settings.enableProviderCLIUpdateChecks)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
    }

    private func masterInstanceRow(_ instance: ProviderInstanceConfig) -> some View {
        let isSelected = draftState.selectedInstanceID == instance.id
        let isProbing = probingInstanceIDs.contains(instance.id)
        let isUpdating = isUpdatingCLI(for: instance.id)
        let status = resolvedStatus(for: instance)
        let hasUpdate = status?.isInstalled == true && status?.versionAdvisory?.status == .behindLatest

        return Button {
            selectInstance(instance)
        } label: {
            HStack(spacing: 8) {
                if isProbing || isUpdating {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.55)
                        .frame(width: 8, height: 8)
                } else {
                    Circle()
                        .fill(statusDotColor(enabled: instance.isEnabled, status: status))
                        .frame(width: 7, height: 7)
                }

                ProviderIconView(instance: instance, kind: instance.kind, size: 18)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(instance.label)
                            .font(.ui(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(instance.isEnabled ? Color.difText : Color.difText3)
                            .lineLimit(1)
                        if !instance.isEnabled {
                            Text(L("Off", "停用"))
                                .font(.code(8.5, weight: .semibold))
                                .foregroundStyle(Color.difText3)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Capsule().fill(Color.difChip))
                        }
                    }
                    Text(instance.kind.displayName)
                        .font(.ui(size: 10))
                        .foregroundStyle(Color.difText3)
                        .lineLimit(1)
                }

                Spacer(minLength: 2)

                if hasUpdate && !isUpdating {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.orange)
                        .help(L(
                            "Update available: v\(status?.versionAdvisory?.latestVersion ?? "")",
                            "有可用更新：v\(status?.versionAdvisory?.latestVersion ?? "")"
                        ))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.difSelection.opacity(0.65) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isSelected ? Color.difAccent.opacity(0.35) : Color.clear, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .difHelp(L("Inspect and configure \(instance.label)", "点击查看并配置 \(instance.label)"))
    }

    // MARK: Detail Pane

    @ViewBuilder
    private var detailPane: some View {
        if let currentDraft = draftState.draft {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        detailHeaderCard(currentDraft)
                        healthCard(currentDraft)
                        if currentDraft.kind == .agy,
                           let loginSession = agyLoginCoordinator.existingSession(for: currentDraft.id),
                           loginSession.phase != .idle {
                            antigravityLoginCard(currentDraft, session: loginSession)
                        }
                        connectionAndBinarySection(currentDraft)
                        providerSpecificSection(currentDraft)
                        modelsSection(currentDraft)
                        quotaSettingsSection(currentDraft)
                        environmentVariablesSection(currentDraft)
                    }
                    .padding(18)
                }

                Rectangle().fill(Color.difHairline).frame(height: 1)

                actionFooter(currentDraft)
            }
            .task(id: currentDraft.id) {
                if viewModel.quotaByInstanceID[currentDraft.id] == nil {
                    viewModel.onRefreshProviderQuota?(currentDraft.id, false)
                }
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "cpu")
                    .font(.ui(size: 28, weight: .light))
                    .foregroundStyle(Color.difText3)
                Text(L("Select or add a provider instance.", "请选择或添加一个 Provider 实例。"))
                    .font(.ui(size: 12))
                    .foregroundStyle(Color.difText3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detailHeaderCard(_ currentDraft: ProviderInstanceConfig) -> some View {
        let trimmedURL = draftState.endpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveURL = URL(string: trimmedURL) ?? currentDraft.endpointURL
        let trimmedWebsite = draftState.websiteText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveWebsite = ProviderSettingsDraftState.normalizedWebsiteURL(from: trimmedWebsite) ?? currentDraft.websiteURL
        let previewInstance: ProviderInstanceConfig = {
            var copy = currentDraft
            copy.endpointURL = effectiveURL
            copy.websiteURL = effectiveWebsite
            return copy
        }()
        let faviconTargetURL = previewInstance.resolvedFaviconSourceURL
        let isFetchingFavicon = ProviderIconService.shared.isFetchingFavicon(for: faviconTargetURL)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProviderIconView(instance: previewInstance, kind: currentDraft.kind, size: 30)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(currentDraft.kind.displayName)
                            .font(.code(10, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(Color.difSelection.opacity(0.6)))

                        Text(currentDraft.id)
                            .font(.code(10.5))
                            .foregroundStyle(Color.difText3)
                            .textSelection(.enabled)
                            .lineLimit(1)
                    }

                    HStack(spacing: 6) {
                        Button {
                            Task { @MainActor in
                                if let pngData = await EntityIconUtils.pickCustomIconPNGData(
                                    title: L("Choose Provider Icon", "选择 Provider 图标")
                                ) {
                                    draftState.draft?.customIconData = pngData
                                    feedbackMessage = nil
                                    feedbackIsError = false
                                }
                            }
                        } label: {
                            Label(L("Change Icon…", "修改图标…"), systemImage: "photo")
                                .font(.ui(size: 10.5, weight: .medium))
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(21))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Upload custom provider icon image", "选择自定义 Provider 图标图片"))

                        if previewInstance.isCustomEndpointInstance && faviconTargetURL != nil {
                            Button {
                                Task { @MainActor in
                                    let ok = await ProviderIconService.shared.fetchFaviconIfNeeded(
                                        for: faviconTargetURL,
                                        forceRefresh: true
                                    )
                                    feedbackMessage = ok
                                        ? L("Fetched domain icon", "已从域名获取图标")
                                        : L("No domain favicon found; using monogram", "未获取到域名图标，已使用字母图标")
                                    feedbackIsError = false
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if isFetchingFavicon {
                                        ProgressView()
                                            .controlSize(.small)
                                            .scaleEffect(0.45)
                                            .frame(width: 10, height: 10)
                                    } else {
                                        Image(systemName: "globe")
                                            .font(.ui(size: 10))
                                    }
                                    Text(L("Fetch Domain Icon", "获取域名图标"))
                                        .font(.ui(size: 10.5, weight: .medium))
                                }
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(21))
                                .liquidGlassControl(.neutral, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isFetchingFavicon)
                            .difHelp(L("Fetch favicon automatically from endpoint domain", "从接口域名自动获取站点图标"))
                        }

                        if currentDraft.customIconData != nil {
                            Button {
                                draftState.draft?.customIconData = nil
                                feedbackMessage = nil
                                feedbackIsError = false
                            } label: {
                                Label(L("Reset Icon", "恢复默认"), systemImage: "arrow.counterclockwise")
                                    .font(.ui(size: 10.5, weight: .medium))
                                    .foregroundStyle(Color.difText2)
                                    .padding(.horizontal, 8)
                                    .frame(height: UI.s(21))
                                    .liquidGlassControl(.neutral, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Restore built-in default provider icon", "恢复为默认 Provider 图标"))
                        }
                    }
                }

                Spacer()

                Toggle(isOn: draftBinding(\.isEnabled, fallback: currentDraft)) {
                    Text(currentDraft.isEnabled ? L("Enabled", "已启用") : L("Disabled", "已停用"))
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(currentDraft.isEnabled ? Color.difText : Color.difText3)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            AgentSettingsRow(title: L("Display Name", "显示名称")) {
                TextField(currentDraft.kind.displayName, text: draftBinding(\.label, fallback: currentDraft))
                    .textFieldStyle(.roundedBorder)
                    .font(.ui(size: 12))
                    .frame(width: UI.s(260))
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
    }

    private func healthCard(_ currentDraft: ProviderInstanceConfig) -> some View {
        let status = resolvedStatus(for: currentDraft)
        let isProbing = probingInstanceIDs.contains(currentDraft.id)
        let isUpdating = isUpdatingCLI(for: currentDraft.id)
        let advisory = status?.versionAdvisory
        let updateState = status?.updateState
        let canAutoUpdate = status?.isInstalled == true
            && !currentDraft.kind.isHTTPAPI
            && advisory?.status == .behindLatest
            && advisory?.canUpdate == true
        let loginSession = currentDraft.kind == .agy ? agyLoginCoordinator.existingSession(for: currentDraft.id) : nil
        let isLoginActive = loginSession?.isActive ?? false
        let showAntigravitySignIn = currentDraft.kind == .agy
            && Self.supportsInteractiveAntigravityLogin(currentDraft.authMethod)
            && !AppEnvironment.isAppStore

        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(statusDotColor(enabled: currentDraft.isEnabled, status: status))
                    .frame(width: 8, height: 8)
                    .padding(.top, 5)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(healthHeadline(for: currentDraft, status: status))
                            .font(.ui(size: 12, weight: .semibold))
                            .foregroundStyle(Color.difText)
                        if let status {
                            Text(status.transportKind.rawValue.uppercased())
                                .font(.code(9, weight: .semibold))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.difChip))
                            if let version = status.effectiveInstalledVersion ?? status.version, !version.isEmpty {
                                Text("v\(version)")
                                    .font(.code(9.5))
                                    .foregroundStyle(Color.difText3)
                            }
                            if status.isInstalled, let advisory {
                                if advisory.status == .behindLatest, let latest = advisory.latestVersion {
                                    Label(L("v\(latest) available", "新版本 v\(latest)"), systemImage: "arrow.up.circle.fill")
                                        .font(.code(9, weight: .semibold))
                                        .foregroundStyle(Color.orange)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                                } else if advisory.status == .current {
                                    Label(L("Latest", "最新"), systemImage: "checkmark.circle")
                                        .font(.code(9, weight: .medium))
                                        .foregroundStyle(Color.difAdded)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.difAdded.opacity(0.12)))
                                }
                            }
                        }
                    }
                    if let exe = status?.executablePath, !exe.isEmpty {
                        Text(exe)
                            .font(.code(10))
                            .foregroundStyle(Color.difText3)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    if let detail = status?.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.ui(size: 11))
                            .foregroundStyle((status?.isInstalled == true && status?.isAuthenticated == true) ? Color.difText2 : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 6) {
                    if canAutoUpdate || isUpdating {
                        Button {
                            triggerUpdateCLI(
                                for: currentDraft,
                                targetVersion: advisory?.canInstallVersion == true ? advisory?.latestVersion : nil
                            )
                        } label: {
                            HStack(spacing: 4) {
                                if isUpdating {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.55)
                                        .frame(width: 11, height: 11)
                                } else {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .font(.ui(size: 10.5, weight: .semibold))
                                }
                                Text(
                                    isUpdating
                                        ? L("Updating…", "更新中…")
                                        : (advisory?.latestVersion.map { L("Update v\($0)", "更新到 v\($0)") } ?? L("Update", "立即更新"))
                                )
                                .font(.ui(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(Color.orange)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isUpdating)
                        .difHelp(L("Automatically download and install the latest CLI version", "自动下载并安装最新 CLI 版本"))
                    }

                    if showAntigravitySignIn {
                        let isAuthenticated = status?.isAuthenticated == true
                        Button {
                            startAntigravityLogin(for: currentDraft)
                        } label: {
                            HStack(spacing: 4) {
                                if isLoginActive {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.55)
                                        .frame(width: 11, height: 11)
                                } else {
                                    Image(systemName: "person.badge.key")
                                        .font(.ui(size: 10.5, weight: .semibold))
                                }
                                Text(
                                    isLoginActive
                                        ? L("Signing in…", "登录中…")
                                        : (isAuthenticated ? L("Re-sign In", "重新登录") : L("Sign In", "登录"))
                                )
                                .font(.ui(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(isAuthenticated ? Color.difText : Color.difAccent)
                            .padding(.horizontal, 10)
                            .frame(height: UI.s(24))
                            .liquidGlassControl(isAuthenticated ? .neutral : .accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isLoginActive)
                        .difHelp(L("Sign in to Antigravity via browser authorization code", "通过浏览器授权码登录 Antigravity"))
                    }

                    Button {
                        probeHealth(for: currentDraft)
                    } label: {
                        HStack(spacing: 4) {
                            if isProbing {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.55)
                                    .frame(width: 11, height: 11)
                            } else {
                                Image(systemName: "stethoscope")
                                    .font(.ui(size: 10.5, weight: .semibold))
                            }
                            Text(L("Probe Health", "检测状态"))
                                .font(.ui(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(24))
                        .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isProbing)
                    .difHelp(L("Check CLI/endpoint reachability, authentication, and CLI updates", "检测该 Provider 可用性、登录状态与 CLI 版本更新"))
                }
            }

            if let advisory, advisory.status == .behindLatest || (updateState != nil && updateState?.status != .idle) {
                cliUpdateDetailsSection(for: currentDraft, advisory: advisory, updateState: updateState, isUpdating: isUpdating)
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
    }

    @ViewBuilder
    private func cliUpdateDetailsSection(
        for config: ProviderInstanceConfig,
        advisory: ProviderVersionAdvisory?,
        updateState: ProviderCLIUpdateState?,
        isUpdating: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle().fill(Color.difHairline).frame(height: 1)

            if let updateState, updateState.status != .idle {
                HStack(spacing: 6) {
                    if isUpdating {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.55)
                            .frame(width: 11, height: 11)
                    } else {
                        Image(systemName: updateStateIcon(for: updateState.status))
                            .font(.ui(size: 11, weight: .semibold))
                            .foregroundStyle(updateStateColor(for: updateState.status))
                    }
                    Text(updateState.message ?? "")
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(updateStateColor(for: updateState.status))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if let output = updateState.output, !output.isEmpty {
                        let expanded = showUpdateOutputForInstanceID.contains(config.id)
                        Button {
                            if expanded {
                                showUpdateOutputForInstanceID.remove(config.id)
                            } else {
                                showUpdateOutputForInstanceID.insert(config.id)
                            }
                        } label: {
                            Text(expanded ? L("Hide Log", "收起日志") : L("View Log", "查看日志"))
                                .font(.ui(size: 10, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 7)
                                .frame(height: UI.s(20))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if let output = updateState.output,
                   !output.isEmpty,
                   showUpdateOutputForInstanceID.contains(config.id) {
                    ScrollView {
                        Text(output)
                            .font(.code(9.5))
                            .foregroundStyle(Color.difText2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: UI.s(110))
                    .padding(7)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.difSidebar.opacity(0.6)))
                }
            } else if let msg = advisory?.message, !msg.isEmpty {
                Text(msg)
                    .font(.ui(size: 11))
                    .foregroundStyle(advisory?.canUpdate == true ? Color.difText2 : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let cmd = advisory?.updateCommand, !cmd.isEmpty, advisory?.status == .behindLatest {
                HStack(spacing: 6) {
                    Text(cmd)
                        .font(.code(10))
                        .foregroundStyle(Color.difText2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.difSidebar.opacity(0.55)))

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        copiedUpdateCommandInstanceID = config.id
                    } label: {
                        Label(
                            copiedUpdateCommandInstanceID == config.id ? L("Copied", "已复制") : L("Copy", "复制"),
                            systemImage: copiedUpdateCommandInstanceID == config.id ? "checkmark" : "doc.on.doc"
                        )
                        .font(.ui(size: 10, weight: .medium))
                        .foregroundStyle(Color.difText2)
                        .padding(.horizontal, 7)
                        .frame(height: UI.s(22))
                        .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func updateStateIcon(for status: ProviderCLIUpdateStatus) -> String {
        switch status {
        case .idle: return "circle"
        case .queued, .running: return "arrow.triangle.2.circlepath"
        case .succeeded: return "checkmark.circle.fill"
        case .unchanged: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private func updateStateColor(for status: ProviderCLIUpdateStatus) -> Color {
        switch status {
        case .idle: return .difText2
        case .queued, .running: return .difAccent
        case .succeeded: return .difAdded
        case .unchanged: return .orange
        case .failed: return .difRemoved
        }
    }

    @ViewBuilder
    private func antigravityLoginCard(
        _ currentDraft: ProviderInstanceConfig,
        session: AntigravityLoginSession
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            switch session.phase {
            case .idle:
                EmptyView()

            case .starting:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                        .frame(width: 13, height: 13)
                    Text(L("Starting Google sign-in…", "正在启动 Google 登录流程…"))
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText)
                    Spacer()
                    Button {
                        session.cancel()
                    } label: {
                        Text(L("Cancel", "取消"))
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(22))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

            case .waitingForCode(let authorizationURL):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "safari")
                            .font(.ui(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.difAccent)
                        Text(L("Google Sign-in", "Google 账号登录"))
                            .font(.ui(size: 12, weight: .semibold))
                            .foregroundStyle(Color.difText)
                        Spacer()
                        Button {
                            session.cancel()
                        } label: {
                            Text(L("Cancel", "取消"))
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 9)
                                .frame(height: UI.s(22))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Text(L(
                        "Finish signing in on the opened webpage, then paste the authorization code (or full callback URL) below:",
                        "请在已打开的网页中完成登录，然后将页面上显示的授权码（或完整回调页 URL）粘贴到下方："
                    ))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText2)
                    .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Button {
                            session.openAuthorizationURL(authorizationURL)
                        } label: {
                            Label(L("Open Browser", "打开浏览器"), systemImage: "arrow.up.right.square")
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 9)
                                .frame(height: UI.s(23))
                                .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            session.copyAuthorizationURL(authorizationURL)
                        } label: {
                            Label(
                                session.copiedLink ? L("Copied", "已复制") : L("Copy Sign-in Link", "复制登录链接"),
                                systemImage: session.copiedLink ? "checkmark" : "doc.on.doc"
                            )
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(23))
                            .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 8) {
                        TextField(
                            L("Paste code from the Antigravity page, or full callback URL", "粘贴页面上的授权码或完整回调 URL"),
                            text: Bindable(session).codeInput
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .onSubmit {
                            session.submitCode()
                        }

                        Button {
                            session.submitCode()
                        } label: {
                            Text(L("Connect", "提交并登录"))
                                .font(.ui(size: 11, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 11)
                                .frame(height: UI.s(24))
                                .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(session.codeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let err = session.inlineValidationError, !err.isEmpty {
                        Text(err)
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difRemoved)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

            case .verifying:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                        .frame(width: 13, height: 13)
                    Text(L("Verifying authorization code…", "正在验证授权码并完成登录…"))
                        .font(.ui(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.difText)
                    Spacer()
                    Button {
                        session.cancel()
                    } label: {
                        Text(L("Cancel", "取消"))
                            .font(.ui(size: 11, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(22))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

            case .failed(let message):
                VStack(alignment: .leading, spacing: 7) {
                    Text(message)
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difRemoved)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Button {
                            startAntigravityLogin(for: currentDraft)
                        } label: {
                            Text(L("Retry", "重试"))
                                .font(.ui(size: 11, weight: .semibold))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(22))
                                .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            session.dismissFailed()
                        } label: {
                            Text(L("Dismiss", "关闭"))
                                .font(.ui(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText2)
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(22))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difAccent.opacity(0.35), lineWidth: 0.75))
    }

    private func connectionAndBinarySection(_ currentDraft: ProviderInstanceConfig) -> some View {
        let isHTTPAPI = currentDraft.kind == .openAIAPI || currentDraft.kind == .anthropicAPI
        let authOptions = relevantAuthMethods(for: currentDraft.kind, including: currentDraft.authMethod)
        let endpointTitle: String = switch currentDraft.kind {
        case .opencode: L("Server URL", "服务器 URL")
        case .openAIAPI, .anthropicAPI: L("Base URL", "API Base URL")
        default: L("Endpoint / Base URL", "Endpoint / Base URL")
        }
        let endpointPlaceholder: String = switch currentDraft.kind {
        case .opencode: "http://127.0.0.1:4096"
        case .openAIAPI: "https://api.openai.com/v1"
        case .anthropicAPI: "https://api.anthropic.com/v1"
        default: "https://..."
        }
        let urlTrimmed = draftState.endpointText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasInvalidURL = !urlTrimmed.isEmpty && URL(string: urlTrimmed)?.scheme == nil

        return VStack(alignment: .leading, spacing: 10) {
            AgentSettingsSectionHeader(
                title: isHTTPAPI
                    ? L("Endpoint & Authentication", "端点与认证")
                    : L("Executable, Endpoint & Auth", "可执行路径、端点与认证")
            )

            if !isHTTPAPI {
                AgentSettingsRow(title: L("Binary Path", "可执行文件路径")) {
                    HStack(spacing: 6) {
                        TextField(
                            defaultBinaryPlaceholder(for: currentDraft.kind),
                            text: Binding(
                                get: { draftState.draft?.executablePath ?? "" },
                                set: { draftState.draft?.executablePath = ProviderInstanceConfig.nonEmpty($0) }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(188))

                        Button {
                            pickExecutable { path in
                                draftState.draft?.executablePath = path
                            }
                        } label: {
                            Text(L("Browse…", "浏览…"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(22))
                                .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Choose custom CLI executable binary", "手动选择 CLI 可执行文件路径"))

                        if currentDraft.executablePath != nil {
                            Button {
                                draftState.draft?.executablePath = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.ui(size: 11.5))
                                    .foregroundStyle(Color.difText3)
                            }
                            .buttonStyle(.plain)
                            .help(L("Reset to automatic", "恢复自动检测"))
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                AgentSettingsRow(title: endpointTitle) {
                    TextField(endpointPlaceholder, text: $draftState.endpointText)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                        .onChange(of: draftState.endpointText) { _, newValue in
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                draftState.draft?.endpointURL = nil
                            } else if let parsed = URL(string: trimmed), parsed.scheme != nil {
                                draftState.draft?.endpointURL = parsed
                            }
                        }
                }
                if hasInvalidURL {
                    Text(L("Enter a full URL including http:// or https://", "请输入包含 http:// 或 https:// 的完整 URL"))
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difRemoved)
                }
            }

            if isHTTPAPI || currentDraft.kind == .acpCustom || currentDraft.isCustomEndpointInstance {
                let webTrimmed = draftState.websiteText.trimmingCharacters(in: .whitespacesAndNewlines)
                let parsedWebsite = ProviderSettingsDraftState.normalizedWebsiteURL(from: webTrimmed)
                let hasInvalidWebsite = !webTrimmed.isEmpty && parsedWebsite == nil
                VStack(alignment: .leading, spacing: 3) {
                    AgentSettingsRow(title: L("Website URL (Icon)", "官网地址（获取图标）")) {
                        TextField("https://example.com", text: $draftState.websiteText)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(11))
                            .frame(width: UI.s(260))
                            .onChange(of: draftState.websiteText) { _, newValue in
                                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    draftState.draft?.websiteURL = nil
                                } else if let parsed = ProviderSettingsDraftState.normalizedWebsiteURL(from: trimmed) {
                                    draftState.draft?.websiteURL = parsed
                                }
                            }
                    }
                    if hasInvalidWebsite {
                        Text(L("Enter a valid website domain or URL (e.g. https://inceptionlabs.ai)", "请输入有效官网域名或 URL（如 https://inceptionlabs.ai）"))
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difRemoved)
                    } else {
                        Text(L("Optional official site URL used to fetch the provider icon when the API host has no favicon.",
                               "可选官网地址：当 API 域名本身没有 favicon 时，将从此地址抓取官网图标。"))
                            .font(.ui(size: 10.5))
                            .foregroundStyle(Color.difText3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            AgentSettingsRow(title: L("Auth Mode", "认证方式")) {
                Picker("", selection: draftBinding(\.authMethod, fallback: currentDraft)) {
                    ForEach(authOptions) { method in
                        Text(authMethodTitle(method, for: currentDraft.kind)).tag(method)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: UI.s(260))
            }

            if !isHTTPAPI {
                AgentSettingsRow(title: L("Launch Arguments", "启动参数")) {
                    TextField(L("Optional extra CLI flags", "可选额外 CLI 参数"), text: $draftState.launchArgsText)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                        .onChange(of: draftState.launchArgsText) { _, newValue in
                            draftState.draft?.customArguments = Self.splitArguments(newValue)
                        }
                }
            }
        }
    }

    @ViewBuilder
    private func providerSpecificSection(_ currentDraft: ProviderInstanceConfig) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            AgentSettingsSectionHeader(
                title: L("\(currentDraft.kind.displayName) Settings", "\(currentDraft.kind.displayName) 专属配置")
            )

            switch currentDraft.kind {
            case .agy:
                AgentSettingsRow(title: L("API Key", "API Key")) {
                    SecureField(
                        L("Gemini / Vertex Express API key", "Gemini 或 Vertex Express API Key"),
                        text: optionalStringBinding(\.apiKey)
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11))
                    .frame(width: UI.s(260))
                }
                AgentSettingsRow(title: L("GCP Project", "GCP 项目 ID")) {
                    TextField("my-project-id", text: optionalStringBinding(\.gcpProject))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }
                AgentSettingsRow(title: L("GCP Location", "GCP 区域")) {
                    TextField("us-central1", text: optionalStringBinding(\.gcpLocation))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }
                Text(L("Google account / Gemini Enterprise reuse your existing plan; API Key & Agent Platform bill to your key or GCP project.",
                       "Google 账号与 Gemini Enterprise 复用现有订阅；API Key 与 Agent Platform 按密钥或 GCP 项目计费。"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)

            case .codex:
                AgentSettingsRow(title: "CODEX_HOME") {
                    directoryField(placeholder: "~/.codex", keyPath: \.isolatedHomePath)
                }
                AgentSettingsRow(title: L("Shadow Home", "Shadow Home 目录")) {
                    directoryField(placeholder: "~/.codex-t3/personal", keyPath: \.shadowHomePath)
                }
                AgentSettingsRow(title: L("API Key (optional)", "API Key（可选）")) {
                    SecureField("OPENAI_API_KEY", text: optionalStringBinding(\.apiKey))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }
                Text(L("Shadow Home keeps auth.json isolated per account while sharing state with CODEX_HOME.",
                       "Shadow Home 可为多账号隔离 auth.json，同时与 CODEX_HOME 共享基础配置。"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)

            case .claude:
                AgentSettingsRow(title: "CLAUDE_CONFIG_DIR") {
                    directoryField(placeholder: "~/.claude", keyPath: \.isolatedHomePath)
                }
                AgentSettingsRow(title: L("Auto-Compact Window", "自动压缩阈值 (tokens)")) {
                    TextField(L("e.g. 300000 (100k–1M)", "如 300000 (10万–100万)"), text: $draftState.autoCompactText)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                        .onChange(of: draftState.autoCompactText) { _, newValue in
                            let digits = newValue.filter(\.isNumber)
                            if digits != newValue {
                                draftState.autoCompactText = digits
                            }
                            draftState.draft?.autoCompactWindow = digits.isEmpty ? nil : Int(digits)
                        }
                }
                AgentSettingsRow(title: L("Idle Compaction", "空闲自动压缩")) {
                    Picker("", selection: Binding(
                        get: { Self.normalizedClaudeIdleUIValue(draftState.draft?.idleCompaction) },
                        set: { newValue in
                            draftState.draft?.idleCompaction = newValue.isEmpty ? nil : newValue
                        }
                    )) {
                        Text(L("Use default", "使用默认")).tag("")
                        Text(L("When you return", "返回会话时")).tag("onReturn")
                        Text(L("Before cache expires", "缓存过期前")).tag("beforeCacheExpires")
                        Text(L("Never", "从不")).tag("off")
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: UI.s(260))
                }
                AgentSettingsRow(title: L("API Key (optional)", "API Key（可选）")) {
                    SecureField("ANTHROPIC_API_KEY", text: optionalStringBinding(\.apiKey))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }

            case .opencode:
                AgentSettingsRow(title: L("Server Password", "服务器密码")) {
                    SecureField(L("Optional HTTP Basic password", "可选 HTTP Basic 密码"), text: optionalStringBinding(\.serverPassword))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }
                Text(L("Leave Server URL empty to let DiffCode spawn a local OpenCode server automatically.",
                       "若留空服务器 URL，DiffCode 将自动按需拉起本地 OpenCode 服务。"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)

            case .grok:
                AgentSettingsRow(title: L("API Key", "API Key")) {
                    SecureField(L("Optional Grok / xAI API key", "可选 Grok / xAI API Key"), text: optionalStringBinding(\.apiKey))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }

            case .pi, .kiro, .fx, .codebuddy:
                AgentSettingsRow(title: L("API Key (optional)", "API Key（可选）")) {
                    SecureField(L("Used when Auth Mode is API Key", "在 API Key 认证模式下使用"), text: optionalStringBinding(\.apiKey))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }

            case .acpCustom:
                AgentSettingsRow(title: L("ACP Source", "ACP 来源")) {
                    GlassTextSegmentedPicker(
                        options: [
                            ("custom", L("Custom Command", "本地命令")),
                            ("registry", L("ACP Registry", "ACP 注册表")),
                        ],
                        selection: Binding(
                            get: {
                                let raw = ProviderInstanceConfig.nonEmpty(draftState.draft?.acpSource)?.lowercased()
                                return raw == "registry" ? "registry" : "custom"
                            },
                            set: { newValue in
                                draftState.draft?.acpSource = newValue
                            }
                        ),
                        fontSize: 11,
                        horizontalPadding: 9,
                        verticalPadding: 4
                    )
                    .frame(width: UI.s(260))
                }

                AgentSettingsRow(title: L("Registry Agent ID", "Registry Agent ID")) {
                    HStack(spacing: 6) {
                        TextField("e.g. devin", text: optionalStringBinding(\.acpRegistryAgentID))
                            .textFieldStyle(.roundedBorder)
                            .font(.code(11))
                            .frame(width: UI.s(188))

                        Menu {
                            if isLoadingRegistry {
                                Text(L("Loading registry…", "正在加载注册表…"))
                            } else if acpRegistryAgents.isEmpty {
                                Button(L("Load ACP Registry…", "加载 ACP 注册表…")) {
                                    loadACPRegistry()
                                }
                            } else {
                                Button(L("Reload ACP Registry", "刷新 ACP 注册表")) {
                                    loadACPRegistry()
                                }
                                Divider()
                                ForEach(acpRegistryAgents) { agent in
                                    Button {
                                        draftState.draft?.acpSource = "registry"
                                        draftState.draft?.acpRegistryAgentID = agent.id
                                        if draftState.draft?.label == T3ProviderKind.acpCustom.displayName || draftState.draft?.label.isEmpty == true {
                                            draftState.draft?.label = agent.name
                                        }
                                    } label: {
                                        Text("\(agent.name) (\(agent.id))")
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if isLoadingRegistry {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.5)
                                        .frame(width: 10, height: 10)
                                }
                                Text(L("Browse", "浏览"))
                                    .font(.ui(size: 10.5, weight: .medium))
                            }
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(22))
                            .liquidGlassControl(.neutral, in: Capsule())
                        }
                        .menuStyle(.borderlessButton)
                        .difHelp(L("Browse agents registered in ACP registry", "从 ACP 官方注册表中浏览并选择 Agent"))
                        .task(id: currentDraft.id) {
                            if currentDraft.kind == .acpCustom && acpRegistryAgents.isEmpty && !isLoadingRegistry {
                                loadACPRegistry()
                            }
                        }
                    }
                }

                if let registryError {
                    Text(registryError)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difRemoved)
                }

                AgentSettingsRow(title: L("Auth Method ID", "认证方法 ID")) {
                    TextField("auto", text: optionalStringBinding(\.acpAuthMethodID))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }

            case .openAIAPI:
                AgentSettingsRow(title: L("API Protocol", "API 协议模式")) {
                    GlassTextSegmentedPicker(
                        options: [
                            (ProviderAPIWireProtocol.openAIChat, L("Chat", "Chat 对话")),
                            (ProviderAPIWireProtocol.openAIResponses, L("Responses", "Responses 推理")),
                            (ProviderAPIWireProtocol.openAIDecisions, L("Decisions", "Decisions 决策")),
                        ],
                        selection: Binding(
                            get: {
                                switch draftState.draft?.apiProtocol ?? .auto {
                                case .openAIChat:
                                    return .openAIChat
                                case .openAIDecisions:
                                    return .openAIDecisions
                                case .openAIResponses, .auto, .anthropicMessages:
                                    return .openAIResponses
                                }
                            },
                            set: { draftState.draft?.apiProtocol = $0 }
                        ),
                        equalWidth: false,
                        fontSize: 11,
                        horizontalPadding: 9,
                        verticalPadding: 4,
                        helps: [
                            .openAIChat: L("OpenAI-compatible /v1/chat/completions", "OpenAI 兼容 /v1/chat/completions 对话接口"),
                            .openAIResponses: L("OpenAI /v1/responses reasoning protocol", "OpenAI /v1/responses 推理协议"),
                            .openAIDecisions: L("Structured /v1/decisions classification & risk-check protocol (e.g. mercury-decide)", "结构化 /v1/decisions 决策协议（如 mercury-decide）"),
                        ]
                    )
                }
                AgentSettingsRow(title: "API Key") {
                    SecureField("sk-...", text: optionalStringBinding(\.apiKey))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }
                Text(L("Supports Chat Completions, Responses (reasoning), and Decisions (/v1/decisions); mercury-decide models auto-route to Decisions.",
                       "兼容 Chat 对话、Responses 推理与 Decisions（/v1/decisions）决策协议；mercury-decide 模型会自动走决策协议。"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)

            case .anthropicAPI:
                AgentSettingsRow(title: L("API Protocol", "API 协议模式")) {
                    Text("Anthropic Messages (/v1/messages)")
                        .font(.code(11))
                        .foregroundStyle(Color.difText2)
                        .frame(width: UI.s(260), alignment: .leading)
                }
                AgentSettingsRow(title: "API Key") {
                    SecureField("sk-ant-...", text: optionalStringBinding(\.apiKey))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .frame(width: UI.s(260))
                }
                Text(L("Streams Anthropic /v1/messages responses with extended thinking blocks and optional custom proxy Base URL.",
                       "支持 Anthropic /v1/messages 流式输出与 Thinking 思考块，可填写自定义中转 Base URL。"))
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func modelsSection(_ currentDraft: ProviderInstanceConfig) -> some View {
        let fetched = fetchedModelsByInstance[currentDraft.id]
            ?? viewModel.availableModels.filter { $0.provider == currentDraft.kind }
        let baseDiscovered = AgentModelDisplayHelpers.baseModels(from: fetched, selectedModelID: nil)
        let isLoading = loadingModelsInstanceID == currentDraft.id
        let disabledSet = Set(currentDraft.disabledModelIDs)

        var rows: [SelectableModelRow] = []
        var seenIDs: Set<String> = []
        let customSet = Set(currentDraft.customModelIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        for customID in currentDraft.customModelIDs {
            let trimmed = customID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenIDs.insert(trimmed).inserted else { continue }
            rows.append(SelectableModelRow(id: trimmed, name: trimmed, isDefault: false, isCustom: true, creditMultiplier: nil, promotionLabel: nil))
        }
        for model in baseDiscovered {
            guard seenIDs.insert(model.id).inserted else { continue }
            rows.append(SelectableModelRow(
                id: model.id,
                name: model.name,
                isDefault: model.isDefault,
                isCustom: customSet.contains(model.id),
                creditMultiplier: model.creditMultiplier,
                promotionLabel: model.promotionLabel
            ))
        }

        let enabledCount = rows.filter { !disabledSet.contains($0.id) }.count
        let trimmedSearch = modelSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !trimmedSearch.isEmpty
        let filteredRows = rows.filter { row in
            let customAlias = ProviderInstanceConfig.nonEmpty(currentDraft.modelDisplayNames[row.id])
            return ProviderSettingsDraftState.matchesModelSearch(
                query: trimmedSearch,
                id: row.id,
                name: row.name,
                alias: customAlias
            )
        }

        return VStack(alignment: .leading, spacing: 10) {
            AgentSettingsSectionHeader(title: L("Models & Visibility", "模型列表与启用控制"))

            HStack(spacing: 8) {
                TextField(L("Add custom model ID (e.g. gpt-5 / claude-sonnet-4-6)", "添加自定义模型 ID"), text: $draftState.newCustomModelID)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11))
                    .onSubmit {
                        addCustomModelID()
                    }
                Button {
                    addCustomModelID()
                } label: {
                    Label(L("Add Model", "添加"), systemImage: "plus")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 9)
                        .frame(height: UI.s(23))
                        .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(draftState.newCustomModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .difHelp(L("Add custom model ID to this provider", "将输入的自定义模型 ID 添加到此 Provider"))
            }

            if !rows.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText3)
                    TextField(L("Search models by ID, name, or alias…", "搜索模型 ID、名称或别名…"), text: $modelSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.ui(size: 11.5))
                    if !modelSearchQuery.isEmpty {
                        Button {
                            modelSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.ui(size: 11))
                                .foregroundStyle(Color.difText3)
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Clear model search", "清空模型搜索"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .glassRecessed(cornerRadius: 7)
            }

            HStack(spacing: 8) {
                Text(
                    isSearching
                        ? L("Enabled \(enabledCount) / \(rows.count) · \(filteredRows.count) matches",
                            "已勾选 \(enabledCount) / \(rows.count) · 匹配 \(filteredRows.count) 项")
                        : L("Enabled \(enabledCount) / \(rows.count) models",
                            "已勾选 \(enabledCount) / \(rows.count) 个模型")
                )
                    .font(.ui(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.difText2)
                Spacer()
                if !filteredRows.isEmpty {
                    Button {
                        setModelsEnabled(true, modelIDs: filteredRows.map(\.id))
                    } label: {
                        Text(isSearching ? L("Select Matches", "全选匹配") : L("Select All", "全选"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 8)
                            .frame(height: UI.s(21))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(isSearching
                        ? L("Enable all matching models in picker", "全选并启用当前搜索匹配的模型")
                        : L("Enable all listed models in picker", "全选并启用列表中的所有模型"))

                    Button {
                        setModelsEnabled(false, modelIDs: filteredRows.map(\.id))
                    } label: {
                        Text(isSearching ? L("Unselect Matches", "全不选匹配") : L("Unselect All", "全不选"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difText2)
                            .padding(.horizontal, 8)
                            .frame(height: UI.s(21))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(isSearching
                        ? L("Disable all matching models in picker", "取消勾选当前搜索匹配的模型")
                        : L("Disable all listed models in picker", "取消勾选列表中的所有模型"))
                }
                Button {
                    fetchModels(for: currentDraft)
                } label: {
                    HStack(spacing: 4) {
                        if isLoading {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.55)
                                .frame(width: 11, height: 11)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.ui(size: 10, weight: .semibold))
                        }
                        Text(L("Fetch Models", "获取模型"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
                .difHelp(L("Fetch latest available models from provider", "从 Provider 拉取最新可用模型列表"))
            }

            if let modelLoadError, !modelLoadError.isEmpty {
                Text(modelLoadError)
                    .font(.ui(size: 10.5))
                    .foregroundStyle(Color.difRemoved)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if rows.isEmpty {
                Text(L("No models loaded yet. Click \"Fetch Models\" or add a custom model ID above.",
                       "暂无模型，请点击“获取模型”或手动添加模型 ID。"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difText3)
                    .padding(.vertical, 6)
            } else if filteredRows.isEmpty {
                HStack(spacing: 8) {
                    Text(L("No models match \"\(trimmedSearch)\".", "未找到匹配“\(trimmedSearch)”的模型。"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                    Button {
                        modelSearchQuery = ""
                    } label: {
                        Text(L("Clear Search", "清空搜索"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.difAccent)
                            .padding(.horizontal, 8)
                            .frame(height: UI.s(20))
                            .liquidGlassControl(.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 6)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(filteredRows) { row in
                            let isChecked = !disabledSet.contains(row.id)
                            let customAlias = ProviderInstanceConfig.nonEmpty(currentDraft.modelDisplayNames[row.id])
                            let effectiveDisplayName = customAlias ?? row.name
                            let isEditingAlias = draftState.editingAliasModelID == row.id

                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    Button {
                                        toggleModelEnabled(modelID: row.id)
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                                .font(.ui(size: 13, weight: .medium))
                                                .foregroundStyle(isChecked ? Color.difAccent : Color.difText3)
                                            Text(effectiveDisplayName)
                                                .font(.ui(size: 11.5, weight: isChecked ? .medium : .regular))
                                                .foregroundStyle(isChecked ? Color.difText : Color.difText3)
                                                .lineLimit(1)
                                            if customAlias != nil {
                                                Text(L("aliased", "已改名"))
                                                    .font(.code(8.5, weight: .semibold))
                                                    .foregroundStyle(Color.difAccent)
                                                    .padding(.horizontal, 4.5)
                                                    .padding(.vertical, 0.5)
                                                    .background(Capsule().fill(Color.difSelection.opacity(0.6)))
                                            }
                                            if effectiveDisplayName != row.id {
                                                Text(row.id)
                                                    .font(.code(10))
                                                    .foregroundStyle(Color.difText3)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                            }
                                            Spacer(minLength: 4)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .difHelp(isChecked ? L("Click to hide \(row.id) from model picker", "点击在模型选择器中隐藏 \(row.id)") : L("Click to show \(row.id) in model picker", "点击在模型选择器中显示 \(row.id)"))

                                    if let multiplier = row.creditMultiplier {
                                        let badge = ProviderModelDescriptor.formatCreditMultiplier(multiplier)
                                        Text(badge)
                                            .font(.code(8.5, weight: .semibold))
                                            .foregroundStyle(multiplier == 0 ? Color.difAdded : Color.difText2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.difChip))
                                    }

                                    if let promo = row.promotionLabel, !promo.isEmpty {
                                        Text(promo)
                                            .font(.ui(size: 8.5, weight: .semibold))
                                            .foregroundStyle(Color.difAdded)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(
                                                Capsule()
                                                    .fill(Color.difAdded.opacity(0.12))
                                                    .overlay(Capsule().strokeBorder(Color.difAdded.opacity(0.45), lineWidth: 0.7))
                                            )
                                    }

                                    if row.isDefault {
                                        Text(L("default", "默认"))
                                            .font(.code(8.5, weight: .bold))
                                            .foregroundStyle(Color.difAccent)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.difChip))
                                    }

                                    if row.isCustom {
                                        Text(L("custom", "自定义"))
                                            .font(.code(8.5, weight: .semibold))
                                            .foregroundStyle(Color.difText2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.difChip))
                                    }

                                    Button {
                                        if isEditingAlias {
                                            draftState.cancelEditingAlias()
                                        } else {
                                            draftState.beginEditingAlias(for: row.id, currentAlias: customAlias)
                                        }
                                    } label: {
                                        Image(systemName: isEditingAlias ? "xmark.circle" : "pencil")
                                            .font(.ui(size: 10, weight: .semibold))
                                            .foregroundStyle(isEditingAlias || customAlias != nil ? Color.difAccent : Color.difText3)
                                    }
                                    .buttonStyle(.plain)
                                    .help(isEditingAlias ? L("Cancel editing", "取消编辑") : L("Set custom display name", "自定义显示名称"))

                                    if customAlias != nil {
                                        Button {
                                            setModelDisplayAlias(nil, forModelID: row.id)
                                        } label: {
                                            Image(systemName: "arrow.counterclockwise")
                                                .font(.ui(size: 9.5, weight: .semibold))
                                                .foregroundStyle(Color.difText3)
                                        }
                                        .buttonStyle(.plain)
                                        .help(L("Restore original name (\(row.name))", "恢复原名称（\(row.name)）"))
                                    }

                                    if row.isCustom {
                                        Button {
                                            removeCustomModelID(row.id)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.ui(size: 9, weight: .bold))
                                                .foregroundStyle(Color.difText3)
                                        }
                                        .buttonStyle(.plain)
                                        .help(L("Remove custom model", "移除自定义模型"))
                                    }
                                }

                                if isEditingAlias {
                                    HStack(spacing: 6) {
                                        TextField(row.name, text: $draftState.editingAliasText)
                                            .textFieldStyle(.roundedBorder)
                                            .font(.ui(size: 11))
                                            .onSubmit {
                                                setModelDisplayAlias(draftState.editingAliasText, forModelID: row.id)
                                            }
                                        Button {
                                            setModelDisplayAlias(draftState.editingAliasText, forModelID: row.id)
                                        } label: {
                                            Text(L("Apply", "确定"))
                                                .font(.ui(size: 10.5, weight: .semibold))
                                                .foregroundStyle(Color.difAccent)
                                                .padding(.horizontal, 8)
                                                .frame(height: UI.s(20))
                                                .liquidGlassControl(.accent, in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                        .difHelp(L("Apply custom display name for this model", "应用该模型的自定义显示名称"))
                                    }
                                    .padding(.leading, 21)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isChecked ? Color.difSelection.opacity(0.24) : Color.clear)
                            )
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: UI.s(220))
                .glassRecessed(cornerRadius: 8)
            }
        }
    }

    private func quotaSettingsSection(_ currentDraft: ProviderInstanceConfig) -> some View {
        let catalog = ProviderQuotaService.defaultCatalog(for: currentDraft.kind)
        let snapshot = viewModel.quotaByInstanceID[currentDraft.id]
        let fetchedItems = snapshot?.items ?? []

        var rows: [QuotaToggleRow] = []
        var seen: Set<String> = []
        let fetchedMap = Dictionary(uniqueKeysWithValues: fetchedItems.map { ($0.id, $0) })

        for cat in catalog where seen.insert(cat.id).inserted {
            let live = fetchedMap[cat.id]
            let liveVal: String? = live.flatMap {
                if let vt = $0.valueText, !vt.isEmpty { return vt }
                if let pct = $0.effectiveRemainingPercent { return L("Remaining \(Int(pct.rounded()))%", "剩余 \(Int(pct.rounded()))%") }
                return nil
            }
            rows.append(QuotaToggleRow(
                id: cat.id,
                title: cat.title,
                brandIcon: cat.brandIcon,
                liveValue: liveVal
            ))
        }
        for item in fetchedItems where seen.insert(item.id).inserted {
            let liveVal: String? = {
                if let vt = item.valueText, !vt.isEmpty { return vt }
                if let pct = item.effectiveRemainingPercent { return L("Remaining \(Int(pct.rounded()))%", "剩余 \(Int(pct.rounded()))%") }
                return nil
            }()
            rows.append(QuotaToggleRow(
                id: item.id,
                title: item.title,
                brandIcon: item.brandIcon,
                liveValue: liveVal
            ))
        }

        let isTestingQuota = testingQuotaInstanceID == currentDraft.id || viewModel.refreshingQuotaInstanceIDs.contains(currentDraft.id)
        let hiddenSet = Set(currentDraft.hiddenQuotaItemIDs)

        return VStack(alignment: .leading, spacing: 10) {
            if currentDraft.kind == .codebuddy {
                codebuddyOAuthSection(for: currentDraft)
            }

            HStack(spacing: 8) {
                AgentSettingsSectionHeader(title: L("Usage & Quota Limits", "用量与配额显示"))
                Spacer()
                Button {
                    testOrRefreshQuota(for: currentDraft)
                } label: {
                    HStack(spacing: 4) {
                        if isTestingQuota {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.5)
                                .frame(width: 10, height: 10)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.ui(size: 10, weight: .semibold))
                        }
                        Text(ProviderInstanceConfig.nonEmpty(currentDraft.usageScript) != nil
                             ? L("Run Script", "执行脚本")
                             : L("Fetch Quota", "获取用量"))
                            .font(.ui(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 9)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isTestingQuota)
                .difHelp(L("Fetch or test provider quota script now", "立即测试脚本或刷新最新配额用量"))
            }

            if !rows.isEmpty {
                VStack(spacing: 0) {
                    ForEach(rows) { row in
                        let isVisible = !hiddenSet.contains(row.id)
                        Button {
                            toggleQuotaVisibility(id: row.id)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isVisible ? "checkmark.square.fill" : "square")
                                    .font(.ui(size: 13))
                                    .foregroundStyle(isVisible ? Color.difAccent : Color.difText3)
                                if let brand = row.brandIcon {
                                    ProviderQuotaBrandGlyphView(brand: brand, size: 13)
                                }
                                Text(row.title)
                                    .font(.ui(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color.difText)
                                Spacer()
                                if let live = row.liveValue {
                                    Text(live)
                                        .font(.code(10.5))
                                        .foregroundStyle(Color.difText2)
                                } else {
                                    Text(row.id)
                                        .font(.code(10))
                                        .foregroundStyle(Color.difText3)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .difHelp(isVisible ? L("Show in bottom quota bar (click to hide)", "当前已在底部配额栏显示，点击隐藏") : L("Hidden in bottom quota bar (click to show)", "当前已在底部配额栏隐藏，点击显示"))
                    }
                }
                .glassRecessed(cornerRadius: 8)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(L("Custom Usage Script (JSON stdout)", "自定义用量获取脚本（输出 JSON 字符串）"))
                        .font(.ui(size: 11, weight: .medium))
                        .foregroundStyle(Color.difText2)
                    Spacer()
                    Button {
                        draftState.draft?.usageScript = ProviderQuotaService.exampleUsageScript()
                    } label: {
                        Text(L("Insert Example", "填入示例"))
                            .font(.ui(size: 10.5, weight: .medium))
                            .padding(.horizontal, 8)
                            .frame(height: UI.s(20))
                            .liquidGlassControl(.neutral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .difHelp(L("Insert an example shell script returning quota JSON", "插入示例脚本（输出标准配额 JSON 格式）"))

                    if ProviderInstanceConfig.nonEmpty(draftState.draft?.usageScript) != nil {
                        Button {
                            draftState.draft?.usageScript = nil
                            usageScriptError = nil
                        } label: {
                            Text(L("Clear", "清空"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.difRemoved)
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(20))
                                .liquidGlassControl(.destructive, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Clear custom usage script and restore built-in fetcher", "清空自定义脚本并恢复内置用量获取"))
                    }
                }

                TextEditor(text: Binding(
                    get: { draftState.draft?.usageScript ?? "" },
                    set: { draftState.draft?.usageScript = $0.isEmpty ? nil : $0 }
                ))
                .font(.code(11))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: UI.s(68), maxHeight: UI.s(120))
                .glassRecessed(cornerRadius: 7)
                .clearSharedWindowUndoOnDisappear()

                if let err = usageScriptError ?? snapshot?.errorMessage, !err.isEmpty {
                    Text(err)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difRemoved)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(L(
                    "Optional zsh script returning JSON, e.g. {\"items\":[{\"id\":\"bal\",\"label\":\"Balance\",\"value\":\"$12.5\",\"remainingPercent\":80}]}. Env: DIF_ENDPOINT_URL, DIF_API_KEY, DIF_PROVIDER_ID, DIF_ISOLATED_HOME.",
                    "可选 zsh 脚本（标准输出返回 JSON），支持数组或 {\"items\":[{\"id\",\"label\",\"value\",\"remainingPercent\",\"resetAt\"}]} 等格式；可读取 DIF_ENDPOINT_URL、DIF_API_KEY、DIF_PROVIDER_ID 等环境变量。留空时内置 Provider 自动使用官方配额接口。"
                ))
                .font(.ui(size: 10))
                .foregroundStyle(Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func toggleQuotaVisibility(id: String) {
        draftState.toggleQuotaVisibility(id: id)
        feedbackMessage = nil
        feedbackIsError = false
    }

    private func testOrRefreshQuota(for currentDraft: ProviderInstanceConfig) {
        let clean = draftState.normalizedForComparison(currentDraft)
        testingQuotaInstanceID = clean.id
        usageScriptError = nil
        Task { @MainActor in
            defer { testingQuotaInstanceID = nil }
            let snap: ProviderQuotaSnapshot
            if let script = ProviderInstanceConfig.nonEmpty(clean.usageScript),
               let onTest = viewModel.onTestProviderUsageScript {
                snap = await onTest(clean, script)
            } else {
                snap = await ProviderQuotaService.shared.fetchQuota(for: clean, forceRefresh: true)
                viewModel.quotaByInstanceID[clean.id] = snap
            }
            usageScriptError = snap.errorMessage
            if clean.kind == .codebuddy {
                let promos = await CodeBuddyAccountService.shared.cachedPromotions(for: clean.id)
                if !promos.isEmpty {
                    await store.refreshProviderModels(for: clean.kind, forceRefresh: false)
                }
            }
        }
    }

    @ViewBuilder
    private func codebuddyOAuthSection(for currentDraft: ProviderInstanceConfig) -> some View {
        let credential = codebuddyCredentialByInstanceID[currentDraft.id]
        let checkInState = viewModel.codebuddyCheckInStateByInstanceID[currentDraft.id] ?? CodeBuddyDailyCheckInState()
        let isClaiming = codebuddyCheckInInFlightInstanceIDs.contains(currentDraft.id)
        let isClaimedToday = checkInState.isClaimedToday()
        let isLoggingIn = codebuddyLoginInFlightID != nil

        VStack(alignment: .leading, spacing: 8) {
            AgentSettingsSectionHeader(title: L("Account Authorization (Total Credits & Promos)", "账号授权（总积分与活动标签）"))

            VStack(alignment: .leading, spacing: 8) {
                if let credential {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.ui(size: 13, weight: .semibold))
                            .foregroundStyle(Color.difAdded)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(credential.displayAccountName)
                                    .font(.ui(size: 12, weight: .semibold))
                                    .foregroundStyle(Color.difText)
                                Text(credential.isEnterprise ? L("Enterprise", "企业版") : L("Personal", "个人版"))
                                    .font(.code(9, weight: .semibold))
                                    .foregroundStyle(Color.difAccent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.difChip))
                            }
                            Text(credential.domain)
                                .font(.code(10))
                                .foregroundStyle(Color.difText3)
                        }
                        Spacer()
                        Button {
                            testOrRefreshQuota(for: currentDraft)
                        } label: {
                            Text(L("Sync Credits", "刷新总积分"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 9)
                                .frame(height: UI.s(22))
                                .liquidGlassControl(.accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(testingQuotaInstanceID == currentDraft.id)

                        Button {
                            signOutCodeBuddyOAuth(for: currentDraft)
                        } label: {
                            Text(L("Sign Out", "退出授权"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.difRemoved)
                                .padding(.horizontal, 9)
                                .frame(height: UI.s(22))
                                .liquidGlassControl(.destructive, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Divider()
                        .opacity(0.45)

                    HStack(spacing: 8) {
                        Toggle(isOn: Binding(
                            get: { checkInState.autoCheckInEnabled },
                            set: { newValue in
                                toggleCodeBuddyAutoCheckIn(newValue, for: currentDraft)
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("Auto-claim WorkBuddy daily credits", "自动领取 WorkBuddy 每日积分"))
                                    .font(.ui(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color.difText)
                                Text(checkInState.resolvedSubtitle(instanceID: currentDraft.id, accountUID: credential.uid))
                                    .font(.ui(size: 10))
                                    .foregroundStyle(
                                        checkInState.hasVisibleError()
                                            ? Color.difRemoved
                                            : (isClaimedToday ? Color.difAdded : Color.difText3)
                                    )
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(.checkbox)

                        Spacer()

                        Button {
                            claimCodeBuddyDailyCredits(for: currentDraft)
                        } label: {
                            HStack(spacing: 4) {
                                if isClaiming {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.55)
                                } else {
                                    Image(systemName: isClaimedToday ? "checkmark.circle.fill" : "gift.fill")
                                        .font(.ui(size: 10, weight: .semibold))
                                }
                                Text(isClaimedToday ? L("Claimed Today", "今日已领取") : L("Claim Today", "立即领取"))
                                    .font(.ui(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(isClaimedToday ? Color.difAdded : Color.difAccent)
                            .padding(.horizontal, 9)
                            .frame(height: UI.s(22))
                            .liquidGlassControl(isClaimedToday ? .neutral : .accent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isClaiming || isClaimedToday)
                    }
                } else {
                    HStack(spacing: 8) {
                        Picker("", selection: $codebuddyAuthRegion) {
                            ForEach(CodeBuddyAuthRegion.allCases) { region in
                                Text(region.displayName).tag(region)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: UI.s(200))

                        Spacer()

                        if isLoggingIn {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.6)
                                Text(L("Waiting for browser sign-in...", "等待浏览器授权…"))
                                    .font(.ui(size: 10.5))
                                    .foregroundStyle(Color.difText2)
                                Button {
                                    cancelCodeBuddyOAuthLogin()
                                } label: {
                                    Text(L("Cancel", "取消"))
                                        .font(.ui(size: 10.5, weight: .medium))
                                        .padding(.horizontal, 8)
                                        .frame(height: UI.s(22))
                                        .liquidGlassControl(.neutral, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        } else {
                            Button {
                                startCodeBuddyOAuthLogin(for: currentDraft)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "person.badge.key")
                                        .font(.ui(size: 10.5, weight: .semibold))
                                    Text(L("Authorize in Browser", "浏览器授权登录"))
                                        .font(.ui(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(Color.difAccent)
                                .padding(.horizontal, 10)
                                .frame(height: UI.s(24))
                                .liquidGlassControl(.accent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Text(L(
                        "Optional: sign in once to fetch total remaining credits on launch/manual refresh (deducted locally after each turn; no background polling) and show model discount badges.",
                        "可选：授权一次后，仅在启动时与手动刷新时同步账户总积分与模型折扣标签（每次对话结束后本地自动扣减，不做后台定时轮询）。"
                    ))
                    .font(.ui(size: 10))
                    .foregroundStyle(Color.difText3)
                    .fixedSize(horizontal: false, vertical: true)
                }

                if let err = codebuddyLoginError, !err.isEmpty {
                    Text(err)
                        .font(.ui(size: 10.5))
                        .foregroundStyle(Color.difRemoved)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .glassRecessed(cornerRadius: 8)
            .task(id: currentDraft.id) {
                await loadCodeBuddyCredential(for: currentDraft.id)
            }
        }
    }

    private func loadCodeBuddyCredential(for instanceID: String) async {
        let cred = await CodeBuddyAccountService.shared.credential(for: instanceID)
        let checkIn = await CodeBuddyAccountService.shared.dailyCheckInState(for: instanceID)
        await MainActor.run {
            if let cred {
                codebuddyCredentialByInstanceID[instanceID] = cred
                viewModel.codebuddyCheckInStateByInstanceID[instanceID] = checkIn
            } else {
                codebuddyCredentialByInstanceID.removeValue(forKey: instanceID)
                viewModel.codebuddyCheckInStateByInstanceID.removeValue(forKey: instanceID)
            }
        }
    }

    private func toggleCodeBuddyAutoCheckIn(_ enabled: Bool, for currentDraft: ProviderInstanceConfig) {
        let instanceID = currentDraft.id
        codebuddyLoginError = nil
        Task { @MainActor in
            do {
                let updated = try await CodeBuddyAccountService.shared.setAutoDailyCheckInEnabled(enabled, for: instanceID)
                guard let cred = codebuddyCredentialByInstanceID[instanceID] else { return }
                viewModel.codebuddyCheckInStateByInstanceID[instanceID] = updated
                if enabled && CodeBuddyAccountService.shouldAttemptAutoDailyCheckIn(
                    state: updated,
                    instanceID: instanceID,
                    accountUID: cred.uid
                ) {
                    claimCodeBuddyDailyCredits(for: currentDraft)
                }
            } catch {
                codebuddyLoginError = error.localizedDescription
            }
        }
    }

    private func claimCodeBuddyDailyCredits(for currentDraft: ProviderInstanceConfig) {
        let instanceID = currentDraft.id
        guard !codebuddyCheckInInFlightInstanceIDs.contains(instanceID) else { return }
        codebuddyCheckInInFlightInstanceIDs.insert(instanceID)
        codebuddyLoginError = nil
        Task { @MainActor in
            defer {
                codebuddyCheckInInFlightInstanceIDs.remove(instanceID)
            }
            do {
                let result = try await CodeBuddyAccountService.shared.performDailyCheckIn(for: instanceID)
                guard codebuddyCredentialByInstanceID[instanceID] != nil else { return }
                viewModel.codebuddyCheckInStateByInstanceID[instanceID] = result.state
                if result.didClaimNewCredits {
                    await ProviderQuotaService.shared.clearCodeBuddyRemoteBalanceCache(for: instanceID)
                    testOrRefreshQuota(for: currentDraft)
                }
            } catch {
                let latest = await CodeBuddyAccountService.shared.dailyCheckInState(for: instanceID)
                guard codebuddyCredentialByInstanceID[instanceID] != nil else { return }
                viewModel.codebuddyCheckInStateByInstanceID[instanceID] = latest
            }
        }
    }

    private func startCodeBuddyOAuthLogin(for currentDraft: ProviderInstanceConfig) {
        let instanceID = currentDraft.id
        let region = codebuddyAuthRegion
        codebuddyLoginError = nil
        codebuddyLoginPollTask?.cancel()

        let task = Task { @MainActor in
            do {
                let start = try await CodeBuddyAccountService.shared.startOAuthLogin(region: region)
                codebuddyLoginInFlightID = start.loginID
                NSWorkspace.shared.open(start.verificationURI)

                let deadline = Date().addingTimeInterval(TimeInterval(start.expiresInSeconds))
                while !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(for: .seconds(2))
                    if Task.isCancelled { break }
                    let poll = await CodeBuddyAccountService.shared.pollOAuthLogin(loginID: start.loginID, instanceID: instanceID)
                    switch poll {
                    case .pending:
                        continue
                    case .succeeded(let cred):
                        codebuddyLoginInFlightID = nil
                        codebuddyCredentialByInstanceID[instanceID] = cred
                        viewModel.codebuddyCheckInStateByInstanceID[instanceID] = await CodeBuddyAccountService.shared.dailyCheckInState(for: instanceID)
                        await ProviderQuotaService.shared.clearCodeBuddyRemoteBalanceCache(for: instanceID)
                        testOrRefreshQuota(for: currentDraft)
                        return
                    case .failed(let msg):
                        codebuddyLoginInFlightID = nil
                        codebuddyLoginError = msg
                        return
                    }
                }
                if !Task.isCancelled {
                    codebuddyLoginInFlightID = nil
                    codebuddyLoginError = L("Sign-in timed out. Please try again.", "登录超时，请重试。")
                }
            } catch {
                codebuddyLoginInFlightID = nil
                codebuddyLoginError = error.localizedDescription
            }
        }
        codebuddyLoginPollTask = task
    }

    private func cancelCodeBuddyOAuthLogin() {
        let loginID = codebuddyLoginInFlightID
        codebuddyLoginPollTask?.cancel()
        codebuddyLoginPollTask = nil
        codebuddyLoginInFlightID = nil
        if let loginID {
            Task {
                await CodeBuddyAccountService.shared.cancelOAuthLogin(loginID: loginID)
            }
        }
    }

    private func signOutCodeBuddyOAuth(for currentDraft: ProviderInstanceConfig) {
        let instanceID = currentDraft.id
        codebuddyLoginError = nil
        Task { @MainActor in
            try? await CodeBuddyAccountService.shared.removeCredential(for: instanceID)
            codebuddyCredentialByInstanceID.removeValue(forKey: instanceID)
            viewModel.codebuddyCheckInStateByInstanceID.removeValue(forKey: instanceID)
            await ProviderQuotaService.shared.clearCodeBuddyRemoteBalanceCache(for: instanceID)
            let snap = await ProviderQuotaService.shared.fetchQuota(for: currentDraft, forceRefresh: false)
            viewModel.quotaByInstanceID[instanceID] = snap
        }
    }

    private func environmentVariablesSection(_ currentDraft: ProviderInstanceConfig) -> some View {
        let sortedKeys = currentDraft.environmentOverrides.keys.sorted()

        return VStack(alignment: .leading, spacing: 10) {
            AgentSettingsSectionHeader(title: L("Environment Variables", "环境变量覆盖"))

            if !sortedKeys.isEmpty {
                VStack(spacing: 6) {
                    ForEach(sortedKeys, id: \.self) { key in
                        HStack(spacing: 8) {
                            Text(key)
                                .font(.code(11, weight: .semibold))
                                .foregroundStyle(Color.difText)
                                .frame(width: UI.s(150), alignment: .leading)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            TextField(
                                "",
                                text: Binding(
                                    get: { draftState.draft?.environmentOverrides[key] ?? "" },
                                    set: { draftState.draft?.environmentOverrides[key] = $0 }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.code(11))
                            Button {
                                draftState.draft?.environmentOverrides.removeValue(forKey: key)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.ui(size: 11))
                                    .foregroundStyle(Color.difRemoved)
                            }
                            .buttonStyle(.plain)
                            .difHelp(L("Remove environment variable \(key)", "删除环境变量 \(key)"))
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                TextField("KEY", text: $draftState.newEnvKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11))
                    .frame(width: UI.s(150))
                TextField("VALUE", text: $draftState.newEnvValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11))
                Button {
                    addEnvironmentVariable()
                } label: {
                    Label(L("Add", "添加"), systemImage: "plus")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difAccent)
                        .padding(.horizontal, 9)
                        .frame(height: UI.s(23))
                        .liquidGlassControl(.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(draftState.newEnvKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .difHelp(L("Add environment variable override", "添加新的环境变量覆盖项"))
            }
        }
    }

    private func actionFooter(_ currentDraft: ProviderInstanceConfig) -> some View {
        let canRemove = viewModel.providerInstances.count > 1

        return HStack(spacing: 10) {
            Button {
                removeInstance(id: currentDraft.id)
            } label: {
                Label(L("Remove Instance", "删除实例"), systemImage: "trash")
                    .font(.ui(size: 11, weight: .medium))
                    .foregroundStyle(canRemove ? Color.difRemoved : Color.difText3)
                    .padding(.horizontal, 10)
                    .frame(height: UI.s(25))
                    .liquidGlassControl(canRemove ? .destructive : .neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!canRemove)
            .help(canRemove ? L("Remove this provider instance", "删除当前 Provider 实例") : L("At least one provider instance must remain", "至少保留一个 Provider 实例"))

            if let feedbackMessage, feedbackIsError {
                Text(feedbackMessage)
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difRemoved)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if isDirty {
                Text(L("Unsaved changes", "有未保存修改"))
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.orange)
            } else if let feedbackMessage {
                Text(feedbackMessage)
                    .font(.ui(size: 11))
                    .foregroundStyle(Color.difAdded)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            if isDirty {
                Button {
                    if draftState.revert() {
                        feedbackMessage = nil
                        feedbackIsError = false
                    }
                } label: {
                    Text(L("Revert", "还原"))
                        .font(.ui(size: 11, weight: .medium))
                        .padding(.horizontal, 10)
                        .frame(height: UI.s(25))
                        .liquidGlassControl(.neutral, in: Capsule())
                }
                .buttonStyle(.plain)
                .difHelp(L("Discard unsaved changes to this provider", "放弃未保存修改并还原"))
            }

            Button {
                saveDraft()
            } label: {
                Text(L("Save Changes", "保存"))
                    .font(.ui(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 12)
                    .frame(height: UI.s(25))
                    .liquidGlassControl(.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("Save provider configuration", "保存当前 Provider 配置"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: Actions & Helpers

    private func selectInstance(_ instance: ProviderInstanceConfig) {
        loadDraft(from: instance)
        modelSearchQuery = ""
        feedbackMessage = nil
        feedbackIsError = false
        modelLoadError = nil
        registryError = nil
        usageScriptError = nil
    }

    private func loadDraft(from instance: ProviderInstanceConfig) {
        draftState.load(from: instance)
    }

    private func addNewInstance(kind: T3ProviderKind) {
        let existingIDs = Set(viewModel.providerInstances.map(\.id))
        let baseSlug = "\(kind.rawValue)-default"
        var candidateID = baseSlug
        var suffix = 2
        while existingIDs.contains(candidateID) {
            candidateID = "\(kind.rawValue)-\(suffix)"
            suffix += 1
        }
        let sameKindCount = viewModel.providerInstances.filter { $0.kind == kind }.count
        let label = sameKindCount == 0 ? kind.displayName : "\(kind.displayName) #\(sameKindCount + 1)"
        let defaultAuth: ProviderAuthMethod = switch kind {
        case .agy: .oauthPersonal
        case .openAIAPI, .anthropicAPI: .apiKey
        default: .cliLogin
        }
        let defaultEndpoint: URL? = switch kind {
        case .openAIAPI: OpenAICompatibleAPIDriver.defaultBaseURL
        case .anthropicAPI: AnthropicAPIDriver.defaultBaseURL
        default: nil
        }
        let defaultProto: ProviderAPIWireProtocol? = switch kind {
        case .openAIAPI: .openAIResponses
        case .anthropicAPI: .anthropicMessages
        default: nil
        }
        let created = ProviderInstanceConfig(
            id: candidateID,
            kind: kind,
            label: label,
            authMethod: defaultAuth,
            endpointURL: defaultEndpoint,
            acpSource: kind == .acpCustom ? "registry" : nil,
            apiProtocol: defaultProto
        )
        saveInstanceToModelAndRegistry(created, announce: L("Added \(label)", "已新增 \(label)"))
        selectInstance(created)
    }

    private func saveDraft() {
        let clean: ProviderInstanceConfig
        switch draftState.validateAndPrepareForSave() {
        case .success(let prepared):
            clean = prepared
        case .failure(.missingDraft):
            return
        case .failure(.invalidEndpointURL):
            feedbackMessage = L("Invalid URL format", "URL 格式无效")
            feedbackIsError = true
            return
        case .failure(.invalidWebsiteURL):
            feedbackMessage = L("Invalid website URL format", "官网地址格式无效")
            feedbackIsError = true
            return
        case .failure(.invalidAutoCompactWindow):
            feedbackMessage = L("Auto-compact window must be 100,000–1,000,000", "自动压缩阈值需在 100,000–1,000,000 之间")
            feedbackIsError = true
            return
        }
        // Sync draftState before calling saveInstanceToModelAndRegistry so .onChange(of: viewModel.providerInstances) sees matching originalSnapshot.
        loadDraft(from: clean)
        saveInstanceToModelAndRegistry(clean, announce: L("Saved changes", "已保存设置"))
        if clean.isCustomEndpointInstance, let faviconSourceURL = clean.resolvedFaviconSourceURL {
            Task { @MainActor in
                _ = await ProviderIconService.shared.fetchFaviconIfNeeded(for: faviconSourceURL, forceRefresh: false)
            }
        }
    }

    private func saveInstanceToModelAndRegistry(_ config: ProviderInstanceConfig, announce: String) {
        if let idx = viewModel.providerInstances.firstIndex(where: { $0.id == config.id }) {
            viewModel.providerInstances[idx] = config
        } else {
            viewModel.providerInstances.append(config)
        }
        feedbackMessage = announce
        feedbackIsError = false

        if let onSave = viewModel.onSaveProviderInstance {
            onSave(config)
        } else {
            Task {
                guard !AppEnvironment.isAppStore else { return }
                try? await ProviderRegistry.shared.upsertConfig(config)
                await ProviderRegistry.shared.clearModelCache(for: config.id)
                await probeHealthAsync(for: config)
            }
        }
    }

    private func removeInstance(id: String) {
        guard viewModel.providerInstances.count > 1 else { return }
        agyLoginCoordinator.cancel(for: id)
        viewModel.providerInstances.removeAll { $0.id == id }
        viewModel.availableProviders.removeAll { $0.instanceID == id }
        localProbedStatuses.removeValue(forKey: id)
        codebuddyCredentialByInstanceID.removeValue(forKey: id)
        viewModel.codebuddyCheckInStateByInstanceID.removeValue(forKey: id)
        if let onRemove = viewModel.onRemoveProviderInstance {
            onRemove(id)
        } else {
            Task {
                guard !AppEnvironment.isAppStore else { return }
                try? await ProviderRegistry.shared.removeConfig(id: id)
                try? await CodeBuddyAccountService.shared.removeCredential(for: id)
                await ProviderQuotaService.shared.clearCodeBuddyRemoteBalanceCache(for: id)
            }
        }
        if let first = viewModel.providerInstances.first {
            selectInstance(first)
        } else {
            draftState.clear()
        }
        feedbackMessage = L("Removed instance", "已删除实例")
        feedbackIsError = false
    }

    private static func supportsInteractiveAntigravityLogin(_ method: ProviderAuthMethod) -> Bool {
        switch method {
        case .oauthPersonal, .oauthBusiness, .cliLogin, .none:
            return true
        case .geminiApiKey, .apiKey, .agentPlatform:
            return false
        }
    }

    private func startAntigravityLogin(for config: ProviderInstanceConfig) {
        guard !AppEnvironment.isAppStore, config.kind == .agy else { return }
        let clean = draftState.normalizedForComparison(config)
        let session = agyLoginCoordinator.session(for: clean.id)
        feedbackMessage = nil
        feedbackIsError = false
        session.start(config: clean) { @MainActor in
            await ProviderRegistry.shared.clearModelCache(for: clean.id)
            viewModel.onResetProviderSessions?(clean.kind, clean.id)
            await probeHealthAsync(for: clean)
            viewModel.onRefreshProviders?()
            viewModel.onRefreshProviderQuota?(clean.id, true)
            feedbackMessage = L("Signed in to Antigravity", "Antigravity 登录成功")
            feedbackIsError = false
        }
    }

    private func probeHealth(for config: ProviderInstanceConfig) {
        let clean = draftState.normalizedForComparison(config)
        Task {
            await probeHealthAsync(for: clean)
        }
    }

    private func probeHealthAsync(for config: ProviderInstanceConfig) async {
        guard !AppEnvironment.isAppStore else { return }
        probingInstanceIDs.insert(config.id)
        defer { probingInstanceIDs.remove(config.id) }
        let status = await ProviderRegistry.shared.probeHealth(
            for: config,
            checkUpdates: store.settings.enableProviderCLIUpdateChecks,
            forceUpdateCheck: true
        )
        localProbedStatuses[config.id] = status
        if let idx = viewModel.availableProviders.firstIndex(where: { $0.instanceID == config.id }) {
            var updated = status
            if updated.updateState == nil {
                updated.updateState = viewModel.availableProviders[idx].updateState
            }
            viewModel.availableProviders[idx] = updated
        } else {
            viewModel.availableProviders.append(status)
        }
        let cwd = viewModel.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let models = try? await ProviderRegistry.shared.listModels(
            for: config.kind,
            config: config,
            cwd: cwd,
            forceRefresh: true
        ), !models.isEmpty {
            fetchedModelsByInstance[config.id] = models
            let others = viewModel.availableModels.filter { $0.provider != config.kind }
            viewModel.availableModels = others + models
        }
    }

    private func triggerCheckAllUpdates() {
        if let onCheck = viewModel.onCheckProviderUpdates {
            onCheck()
            return
        }
        Task {
            guard !AppEnvironment.isAppStore else { return }
            viewModel.isCheckingProviderUpdates = true
            defer { viewModel.isCheckingProviderUpdates = false }
            let configs = await ProviderRegistry.shared.loadConfigs()
            let statuses = await ProviderRegistry.shared.probeAllHealth(
                configs: configs,
                checkUpdates: true,
                forceUpdateCheck: true,
                includeDisabled: true
            )
            viewModel.providerInstances = configs
            viewModel.availableProviders = statuses
            for status in statuses {
                if let id = status.instanceID {
                    localProbedStatuses[id] = status
                }
            }
        }
    }

    private func triggerUpdateCLI(for config: ProviderInstanceConfig, targetVersion: String?) {
        let clean = draftState.normalizedForComparison(config)
        if let onUpdate = viewModel.onUpdateProviderCLI {
            onUpdate(clean, targetVersion)
            return
        }
        Task {
            guard !AppEnvironment.isAppStore else { return }
            viewModel.updatingProviderInstanceIDs.insert(clean.id)
            defer { viewModel.updatingProviderInstanceIDs.remove(clean.id) }
            let current = resolvedStatus(for: clean)
            let state = await ProviderCLIMaintenanceService.shared.updateProvider(
                config: clean,
                currentStatus: current,
                targetVersion: targetVersion
            ) { progressState in
                await MainActor.run {
                    if let idx = viewModel.availableProviders.firstIndex(where: { $0.instanceID == clean.id }) {
                        viewModel.availableProviders[idx].updateState = progressState
                    }
                    localProbedStatuses[clean.id]?.updateState = progressState
                }
            }
            var refreshed = await ProviderRegistry.shared.probeHealth(
                for: clean,
                checkUpdates: true,
                forceUpdateCheck: true
            )
            refreshed.updateState = state
            localProbedStatuses[clean.id] = refreshed
            if let idx = viewModel.availableProviders.firstIndex(where: { $0.instanceID == clean.id }) {
                viewModel.availableProviders[idx] = refreshed
            } else {
                viewModel.availableProviders.append(refreshed)
            }
        }
    }

    private func triggerUpdateAllCLIs() {
        if let onUpdateAll = viewModel.onUpdateAllProviderCLIs {
            onUpdateAll()
            return
        }
        for instance in updatableOutdatedInstances {
            triggerUpdateCLI(for: instance, targetVersion: nil)
        }
    }

    private func refreshAllProviders() {
        Task {
            guard !AppEnvironment.isAppStore else { return }
            let configs = await ProviderRegistry.shared.loadConfigs()
            let statuses = await ProviderRegistry.shared.probeAllHealth(
                configs: configs,
                checkUpdates: store.settings.enableProviderCLIUpdateChecks,
                forceUpdateCheck: true,
                includeDisabled: true
            )
            viewModel.providerInstances = configs
            viewModel.availableProviders = statuses
            for status in statuses {
                if let id = status.instanceID {
                    localProbedStatuses[id] = status
                }
            }
            viewModel.onRefreshProviders?()
        }
    }

    private func fetchModels(for config: ProviderInstanceConfig) {
        let clean = draftState.normalizedForComparison(config)
        loadingModelsInstanceID = clean.id
        modelLoadError = nil
        Task {
            defer {
                if loadingModelsInstanceID == clean.id {
                    loadingModelsInstanceID = nil
                }
            }
            guard !AppEnvironment.isAppStore else { return }
            do {
                let cwd = viewModel.activeRepoOrWorktreeRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
                let models = try await ProviderRegistry.shared.listModels(
                    for: clean.kind,
                    config: clean,
                    cwd: cwd,
                    forceRefresh: true
                )
                fetchedModelsByInstance[clean.id] = models
                let others = viewModel.availableModels.filter { $0.provider != clean.kind }
                viewModel.availableModels = others + models
            } catch {
                modelLoadError = error.localizedDescription
            }
        }
    }

    private func loadACPRegistry() {
        guard !AppEnvironment.isAppStore else { return }
        isLoadingRegistry = true
        registryError = nil
        Task {
            defer { isLoadingRegistry = false }
            do {
                let index = try await ACPRegistryClient.fetchRegistry()
                acpRegistryAgents = index.agents.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            } catch {
                registryError = error.localizedDescription
            }
        }
    }

    private func addCustomModelID() {
        let added = draftState.newCustomModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        draftState.addCustomModelID()
        if !added.isEmpty,
           !ProviderSettingsDraftState.matchesModelSearch(
               query: modelSearchQuery,
               id: added,
               name: added,
               alias: draftState.draft?.modelDisplayNames[added]
           ) {
            modelSearchQuery = ""
        }
        feedbackMessage = nil
        feedbackIsError = false
    }

    private func removeCustomModelID(_ modelID: String) {
        draftState.removeCustomModelID(modelID)
        feedbackMessage = nil
        feedbackIsError = false
    }

    private func toggleModelEnabled(modelID: String) {
        draftState.toggleModelEnabled(modelID: modelID)
        feedbackMessage = nil
        feedbackIsError = false
    }

    private func setModelsEnabled(_ enabled: Bool, modelIDs: [String]) {
        draftState.setModelsEnabled(enabled, modelIDs: modelIDs)
        feedbackMessage = nil
        feedbackIsError = false
    }

    private func setModelDisplayAlias(_ rawName: String?, forModelID modelID: String) {
        draftState.setModelDisplayAlias(rawName, forModelID: modelID)
        feedbackMessage = nil
        feedbackIsError = false
    }

    private func addEnvironmentVariable() {
        draftState.addEnvironmentVariable()
        feedbackMessage = nil
        feedbackIsError = false
    }

    private func pickExecutable(onPick: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.begin { response in
            if response == .OK, let path = panel.url?.path {
                onPick(path)
            }
        }
    }

    private func pickDirectory(onPick: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.begin { response in
            if response == .OK, let path = panel.url?.path {
                onPick(path)
            }
        }
    }

    // MARK: Bindings & Formatting Helpers

    private func draftBinding<T>(_ keyPath: WritableKeyPath<ProviderInstanceConfig, T>, fallback: ProviderInstanceConfig) -> Binding<T> {
        Binding(
            get: { (draftState.draft ?? fallback)[keyPath: keyPath] },
            set: { draftState.draft?[keyPath: keyPath] = $0 }
        )
    }

    private func optionalStringBinding(_ keyPath: WritableKeyPath<ProviderInstanceConfig, String?>) -> Binding<String> {
        Binding(
            get: { draftState.draft?[keyPath: keyPath] ?? "" },
            set: { draftState.draft?[keyPath: keyPath] = ProviderInstanceConfig.nonEmpty($0) }
        )
    }

    private func directoryField(placeholder: String, keyPath: WritableKeyPath<ProviderInstanceConfig, String?>) -> some View {
        HStack(spacing: 6) {
            TextField(placeholder, text: optionalStringBinding(keyPath))
                .textFieldStyle(.roundedBorder)
                .font(.code(11))
                .frame(width: UI.s(188))
            Button {
                pickDirectory { path in
                    draftState.draft?[keyPath: keyPath] = path
                }
            } label: {
                Text(L("Browse…", "浏览…"))
                    .font(.ui(size: 10.5, weight: .medium))
                    .padding(.horizontal, 8)
                    .frame(height: UI.s(22))
                    .liquidGlassControl(.neutral, in: Capsule())
            }
            .buttonStyle(.plain)
            .difHelp(L("Choose directory via Finder", "通过访达选择本地目录"))
        }
    }

    private func resolvedStatus(for config: ProviderInstanceConfig) -> ProviderHealthStatus? {
        let local = localProbedStatuses[config.id]
        let remote = agentSettingsHealthStatus(for: config, in: viewModel.availableProviders)
        switch (local, remote) {
        case (let l?, let r?):
            var chosen = l.checkedAt >= r.checkedAt ? l : r
            if chosen.updateState == nil {
                chosen.updateState = r.updateState ?? l.updateState
            }
            if chosen.versionAdvisory == nil {
                chosen.versionAdvisory = r.versionAdvisory ?? l.versionAdvisory
            }
            return chosen
        case (let l?, nil):
            return l
        case (nil, let r?):
            return r
        case (nil, nil):
            return nil
        }
    }

    private func statusDotColor(enabled: Bool, status: ProviderHealthStatus?) -> Color {
        guard enabled else { return Color.difText3.opacity(0.45) }
        guard let status else { return Color.difText3.opacity(0.6) }
        if !status.isInstalled { return .difRemoved }
        return status.isAuthenticated ? .difAdded : .orange
    }

    private func healthHeadline(for config: ProviderInstanceConfig, status: ProviderHealthStatus?) -> String {
        if !config.isEnabled {
            return L("Disabled", "已停用")
        }
        guard let status else {
            return L("Not probed yet", "尚未检测")
        }
        if !status.isInstalled {
            return L("Not Installed", "未安装")
        }
        return status.isAuthenticated
            ? L("Ready & Authenticated", "已就绪并完成认证")
            : L("Installed · Sign-in Required", "已安装 · 需要认证")
    }

    private func defaultBinaryPlaceholder(for kind: T3ProviderKind) -> String {
        switch kind {
        case .agy: return "agy"
        case .codex: return "codex"
        case .claude: return "claude"
        case .opencode: return "opencode"
        case .pi: return "pi"
        case .grok: return "grok"
        case .kiro: return "kiro-cli"
        case .fx: return "fx"
        case .codebuddy: return "codebuddy"
        case .acpCustom: return L("Automatic / executable", "自动或自定义路径")
        case .openAIAPI: return "openai-api"
        case .anthropicAPI: return "anthropic-api"
        }
    }

    private func relevantAuthMethods(for kind: T3ProviderKind, including current: ProviderAuthMethod) -> [ProviderAuthMethod] {
        var methods: [ProviderAuthMethod] = switch kind {
        case .agy:
            [.oauthPersonal, .oauthBusiness, .geminiApiKey, .agentPlatform]
        case .openAIAPI, .anthropicAPI:
            [.apiKey, .none]
        default:
            [.cliLogin, .apiKey, .none]
        }
        if !methods.contains(current) {
            methods.append(current)
        }
        return methods
    }

    private func authMethodTitle(_ method: ProviderAuthMethod, for kind: T3ProviderKind) -> String {
        switch method {
        case .oauthPersonal:
            return kind == .agy ? L("Google Account (Personal)", "Google 账号（个人）") : "OAuth Personal"
        case .oauthBusiness:
            return L("Gemini Enterprise (OAuth)", "Gemini Enterprise")
        case .geminiApiKey:
            return L("Gemini API Key", "Gemini API Key")
        case .agentPlatform:
            return L("Agent Platform (Vertex AI)", "Agent Platform (Vertex AI)")
        case .apiKey:
            return L("API Key", "API Key")
        case .cliLogin:
            return L("CLI Login", "CLI 登录")
        case .none:
            return L("None", "无认证")
        }
    }

    private static func normalizedClaudeIdleUIValue(_ raw: String?) -> String {
        guard let trimmed = ProviderInstanceConfig.nonEmpty(raw) else { return "" }
        switch trimmed {
        case "default":
            return ""
        case "after_return", "onReturn":
            return "onReturn"
        case "before_cache_expires", "beforeCacheExpires":
            return "beforeCacheExpires"
        case "never", "off":
            return "off"
        default:
            return ""
        }
    }

    private static func splitArguments(_ raw: String) -> [String] {
        raw.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

/// Shared card configuring keyboard/mouse idle-based routing between desktop notifications and mobile push channels.
struct NotificationRoutingSettingsCard: View {
    @Binding var config: NotificationRoutingConfig
    var onChanged: (NotificationRoutingConfig) -> Void

    @State private var thresholdSecondsText: String = ""

    private static let presetSeconds: [(seconds: Int, en: String, zh: String)] = [
        (30, "30s", "30 秒"),
        (60, "1m", "1 分钟"),
        (120, "2m", "2 分钟"),
        (300, "5m", "5 分钟"),
    ]

    var body: some View {
        let currentSeconds = Int(NotificationRoutingConfig.clampedThreshold(config.idleThresholdSeconds).rounded())
        VStack(alignment: .leading, spacing: 8) {
            Toggle(
                L(
                    "Route by system keyboard/mouse idle (Desktop when active, Mobile when idle)",
                    "按系统键鼠空闲状态分流（有操作仅发桌面，空闲转手机推送）"
                ),
                isOn: Binding(
                    get: { config.routeBySystemIdle },
                    set: { enabled in
                        var updated = config
                        updated.routeBySystemIdle = enabled
                        config = updated
                        onChanged(updated)
                    }
                )
            )
            .font(.ui(size: 11.5, weight: .medium))

            Text(
                L(
                    "When recent keyboard or mouse input is detected (< threshold), only macOS desktop notifications are shown and mobile pushes are skipped. After continuous idle reaches the threshold, alerts switch to mobile push (T3 Relay & Direct Push) without requiring Accessibility or Input Monitoring permissions.",
                    "检测到系统键盘或鼠标有操作（空闲时间小于阈值）时，仅发 macOS 桌面通知并跳过手机推送；连续无操作达到阈值后，自动改为发送手机推送（同时适用于 T3 Relay 与直连推送，无需辅助功能或输入监控权限）。"
                )
            )
            .font(.ui(size: 10.5))
            .foregroundStyle(Color.difText3)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text(L("Idle Threshold", "空闲阈值"))
                    .font(.ui(size: 11.5))
                    .foregroundStyle(Color.difText2)

                HStack(spacing: 4) {
                    ForEach(Self.presetSeconds, id: \.seconds) { preset in
                        let selected = currentSeconds == preset.seconds
                        Button {
                            applyThresholdSeconds(preset.seconds)
                        } label: {
                            Text(L(preset.en, preset.zh))
                                .font(.ui(size: 10.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.difAccent : Color.difText2)
                                .padding(.horizontal, 8)
                                .frame(height: UI.s(21))
                                .liquidGlassControl(selected ? .accent : .neutral, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    TextField("60", text: $thresholdSecondsText)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(11))
                        .multilineTextAlignment(.trailing)
                        .frame(width: UI.s(54))
                        .onChange(of: thresholdSecondsText) { _, raw in
                            let digits = raw.filter(\.isNumber)
                            if digits != raw {
                                thresholdSecondsText = digits
                            }
                            if let parsed = Int(digits), parsed >= Int(NotificationRoutingConfig.minimumIdleThresholdSeconds) {
                                let clamped = Int(NotificationRoutingConfig.clampedThreshold(TimeInterval(parsed)).rounded())
                                if clamped != Int(config.idleThresholdSeconds.rounded()) {
                                    var updated = config
                                    updated.idleThresholdSeconds = TimeInterval(clamped)
                                    config = updated
                                    onChanged(updated)
                                }
                            }
                        }
                        .onSubmit {
                            commitTypedThreshold()
                        }

                    Text(L("sec", "秒"))
                        .font(.ui(size: 11))
                        .foregroundStyle(Color.difText3)
                }
            }
            .disabled(!config.routeBySystemIdle)
            .opacity(config.routeBySystemIdle ? 1 : 0.55)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.difPanel))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.difHairline, lineWidth: 0.75))
        .onAppear {
            thresholdSecondsText = String(currentSeconds)
        }
        .onChange(of: config.idleThresholdSeconds) { _, newValue in
            let clamped = Int(NotificationRoutingConfig.clampedThreshold(newValue).rounded())
            let formatted = String(clamped)
            if thresholdSecondsText != formatted {
                thresholdSecondsText = formatted
            }
        }
    }

    private func applyThresholdSeconds(_ seconds: Int) {
        let clamped = Int(NotificationRoutingConfig.clampedThreshold(TimeInterval(seconds)).rounded())
        var updated = config
        updated.idleThresholdSeconds = TimeInterval(clamped)
        config = updated
        thresholdSecondsText = String(clamped)
        onChanged(updated)
    }

    private func commitTypedThreshold() {
        let parsed = Int(thresholdSecondsText) ?? Int(NotificationRoutingConfig.defaultIdleThresholdSeconds)
        applyThresholdSeconds(parsed)
    }
}
