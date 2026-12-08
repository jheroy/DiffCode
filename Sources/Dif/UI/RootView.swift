import SwiftUI
import UniformTypeIdentifiers

/// Shared horizontal column geometry for `RootView` and primary-pane-centered popups.
struct PrimaryWorkspaceColumnsLayout: Equatable, Sendable {
    let sidebarFraction: Double?
    let listFraction: Double?
    let showSidebarSlot: Bool
    let showListSlot: Bool
    let activeSidebarWidth: CGFloat
    let activeListWidth: CGFloat
    let minPrimaryWidth: CGFloat
    let maxAgentPaneWidth: CGFloat
    let hasRightAgentPane: Bool
    let primaryPaneCenterX: CGFloat

    @MainActor
    static func compute(windowWidth: CGFloat, store: AppStore) -> PrimaryWorkspaceColumnsLayout {
        let settings = store.settings
        let hasRightAgentPane = !AppEnvironment.isAppStore
            && store.agentPaneVisible
            && settings.agentLayoutMode == .rightPane
        let showProjectList = store.isProjectListShown
        let resizeAnim = store.leftColumnsAnimation
        let sidebarFraction: Double? = resizeAnim.flatMap { anim in
            anim.animatesSidebar ? anim.sidebarFraction(forWindowWidth: windowWidth) : nil
        }
        let listFraction: Double? = resizeAnim.flatMap { anim in
            anim.animatesList ? anim.listFraction(forWindowWidth: windowWidth) : nil
        }
        let showSidebarSlot = store.sidebarVisible || (sidebarFraction ?? 0) > 0
        let showListSlot = (showProjectList || (listFraction ?? 0) > 0) && store.currentProject != nil
        let sidebarFullWidth = settings.sidebarWidth + IslandStyle.gap
        let listFullWidth = settings.listWidth + IslandStyle.gap
        let activeSidebarWidth = showSidebarSlot
            ? (sidebarFraction.map { sidebarFullWidth * $0 } ?? sidebarFullWidth)
            : 0
        let activeListWidth = showListSlot
            ? (listFraction.map { listFullWidth * $0 } ?? listFullWidth)
            : 0
        let proxyWidth = max(0, Double(windowWidth - IslandStyle.outerPadding * 2))
        let totalInnerWidth = LeftColumnsWindowGeometry.effectiveTotalInnerWidth(proxyWidth: proxyWidth)
        let leftColumnsWidth = activeSidebarWidth + activeListWidth
        let centerRemaining = max(0.0, totalInnerWidth - leftColumnsWidth)
        let minPrimaryWidth = hasRightAgentPane
            ? min(320.0, max(180.0, centerRemaining * 0.45))
            : min(320.0, centerRemaining)
        let availableForAgent = centerRemaining - minPrimaryWidth - IslandStyle.gap
        let effectiveLowerBound = min(Settings.agentPaneRange.lowerBound, max(180.0, availableForAgent))
        let maxAgentPaneWidth = max(
            effectiveLowerBound,
            min(Settings.agentPaneRange.upperBound, availableForAgent)
        )
        let rightColumnsWidth: CGFloat = hasRightAgentPane
            ? (IslandStyle.gap + min(settings.agentPaneWidth, maxAgentPaneWidth))
            : 0
        let primaryPaneCenterX = PopupResizeGeometry.primaryPaneHorizontalCenter(
            windowWidth: windowWidth,
            outerPadding: IslandStyle.outerPadding,
            leftColumnsWidth: activeSidebarWidth + activeListWidth,
            rightColumnsWidth: rightColumnsWidth
        )
        return PrimaryWorkspaceColumnsLayout(
            sidebarFraction: sidebarFraction,
            listFraction: listFraction,
            showSidebarSlot: showSidebarSlot,
            showListSlot: showListSlot,
            activeSidebarWidth: activeSidebarWidth,
            activeListWidth: activeListWidth,
            minPrimaryWidth: minPrimaryWidth,
            maxAgentPaneWidth: maxAgentPaneWidth,
            hasRightAgentPane: hasRightAgentPane,
            primaryPaneCenterX: primaryPaneCenterX
        )
    }
}

struct RootView: View {
    @Environment(AppStore.self) private var store
    @State private var dropTargeted = false
    @State private var mainAgentHostPool = AgentTimelineHostPool()

    var body: some View {
        @Bindable var settings = store.settings
        @Bindable var agentWorkspace = store.agentWorkspace
        ZStack(alignment: .top) {
            GeometryReader { proxy in
                let currentWindowWidth = CGFloat(proxy.size.width) + CGFloat(IslandStyle.outerPadding * 2)
                let layout = PrimaryWorkspaceColumnsLayout.compute(windowWidth: currentWindowWidth, store: store)
                let sidebarFraction = layout.sidebarFraction
                let listFraction = layout.listFraction
                let showSidebarSlot = layout.showSidebarSlot
                let showListSlot = layout.showListSlot
                let activeSidebarWidth = layout.activeSidebarWidth
                let activeListWidth = layout.activeListWidth
                let minPrimaryWidth = layout.minPrimaryWidth
                let hasRightAgentPane = layout.hasRightAgentPane
                let maxAgentPaneWidth = layout.maxAgentPaneWidth
                HStack(alignment: .top, spacing: 0) {
                    if showSidebarSlot {
                        let animatingSidebar = sidebarFraction != nil
                        HStack(spacing: 0) {
                            SidebarView()
                                .frame(width: settings.sidebarWidth)
                            ResizeHandle(width: $settings.sidebarWidth, range: Settings.sidebarRange, islandGap: true) { settings.save() }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(width: animatingSidebar ? activeSidebarWidth : nil, alignment: .leading)
                        .opacity(sidebarFraction.map { 0.25 + 0.75 * $0 } ?? 1)
                        .geometryGroup()
                        .clipped()
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    if showListSlot, let project = store.currentProject {
                        let animatingList = listFraction != nil
                        HStack(spacing: 0) {
                            ProjectPanel(project: project)
                                .frame(width: settings.listWidth)
                            ResizeHandle(width: $settings.listWidth, range: 236...620, islandGap: true) { settings.save() }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(
                            width: animatingList ? activeListWidth : nil,
                            alignment: showSidebarSlot ? .trailing : .leading
                        )
                        .opacity(listFraction.map { 0.25 + 0.75 * $0 } ?? 1)
                        .geometryGroup()
                        .clipped()
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    // Primary center column: the main file/diff viewer (or status/agent replacement) with the
                    // integrated terminal stacked directly below it so their widths match.
                    VStack(spacing: 0) {
                        Group {
                            if store.gitMissing {
                                GitMissingView()
                                    .islandCard(background: .difWindow)
                            } else if let project = store.currentProject {
                                if project.needsAccess {
                                    AccessNeededView(project: project)
                                        .islandCard(background: .difWindow)
                                } else if !AppEnvironment.isAppStore && store.agentPaneVisible && settings.agentLayoutMode == .replaceViewer {
                                    AgentWorkspaceView(viewModel: store.agentWorkspace, externalHostPool: mainAgentHostPool)
                                        .islandCard(background: .difWindow)
                                } else {
                                    ViewerPanel(project: project)
                                        .islandCard(background: .difWindow)
                                }
                            } else {
                                if !AppEnvironment.isAppStore && store.agentPaneVisible && settings.agentLayoutMode == .replaceViewer {
                                    AgentWorkspaceView(viewModel: store.agentWorkspace, externalHostPool: mainAgentHostPool)
                                        .islandCard(background: .difWindow)
                                } else {
                                    WelcomeView()
                                        .islandCard(background: .difWindow)
                                }
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)

                        if let project = store.terminalPanelProject, store.terminals.isVisible {
                            // Keep enough height above the terminals for the viewer header and a usable code strip.
                            let ceiling = max(120, Double(proxy.size.height - SidebarView.minimumHeight(titlebar: store.titlebarHeight) - IslandStyle.gap))
                            HorizontalResizeHandle(height: $settings.terminalHeight, range: 120...ceiling, islandGap: true) { settings.save() }
                            TerminalPanel(project: project)
                                .frame(height: min(settings.terminalHeight, ceiling).rounded(.down))
                                .islandCard(background: .difWindow)
                        }
                    }
                    .frame(minWidth: minPrimaryWidth, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)

                    if hasRightAgentPane {
                        ResizeHandle(
                            width: $settings.agentPaneWidth,
                            range: Settings.agentPaneRange.lowerBound...max(Settings.agentPaneRange.lowerBound, maxAgentPaneWidth),
                            islandGap: true,
                            invertDirection: true
                        ) {
                            settings.save()
                        }
                        AgentWorkspaceView(viewModel: store.agentWorkspace, externalHostPool: mainAgentHostPool)
                            .frame(width: min(settings.agentPaneWidth, maxAgentPaneWidth))
                            .islandCard(background: .difWindow)
                            .geometryGroup()
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                // Never taller than the window, nor wider than it. Whatever cannot shrink that far is cut at the
                // bottom or the right, rather than pushing other columns off the window.
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(IslandStyle.outerPadding)

            if let session = store.mergeSession {
                ThreeWayMergeView(session: session)
                    .zIndex(5)
            }

            if let popup = store.popup {
                PopupLayer(popup: popup)
                    .transition(.opacity.animation(.easeOut(duration: 0.1)))
                    .zIndex(10)
            }

            if !AppEnvironment.isAppStore,
               store.agentWorkspace.layoutMode != .detachedWindow,
               let previewTarget = store.agentWorkspace.activeImagePreview {
                AgentImageLightboxOverlay(
                    target: previewTarget,
                    onDismiss: { store.agentWorkspace.activeImagePreview = nil }
                )
                .transition(.opacity.animation(.easeOut(duration: 0.14)))
                .zIndex(25)
            }

            if let toast = store.toast {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Text(toast)
                            .font(.ui(size: 12.5, weight: .medium))
                            .foregroundStyle(Color.difText)
                        if let action = store.toastAction {
                            Button {
                                store.dismissToast()
                                action.handler()
                            } label: {
                                Text(action.title)
                                    .font(.ui(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color.difAccent)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .difHelp(action.title)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassCapsule()
                    .padding(.bottom, 28)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                // Only a toast with a button takes clicks; a plain one never gets in the way of what is under it.
                .allowsHitTesting(store.toastAction != nil)
                .zIndex(20)
            }

            if dropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.difAccent, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.difAccent.opacity(0.08))
                    .padding(10)
                    .allowsHitTesting(false)
                    .zIndex(30)
            }
        }
        .background {
            Color(NSColor.dyn(0xECEFF5, 0x0B0C0F, lightAlpha: 0.52, darkAlpha: 0.64))
            WindowDragArea()
        }
        .environment(\.keepGlassWhenInactive, settings.keepGlassWhenInactive)
        .ignoresSafeArea()
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            Task { @MainActor in
                var urls: [URL] = []
                for provider in providers {
                    if let url = await Self.fileURL(from: provider) { urls.append(url) }
                }
                store.addProjects(urls)
            }
            return true
        }
        .sheet(
            item: Binding(
                get: {
                    agentWorkspace.layoutMode != .detachedWindow ? agentWorkspace.pendingRollbackTurnTarget : nil
                },
                set: { newValue in
                    agentWorkspace.pendingRollbackTurnTarget = newValue
                }
            )
        ) { target in
            AlmaRollbackFilesSheet(
                turnNumber: target.turnNumber,
                files: target.turn.changedFiles,
                repoRootPath: target.repoRootPath,
                initialRollbackConversationToo: target.rollbackConversationToo,
                onOpenFileDiff: { file in
                    agentWorkspace.onOpenTurnChangedFileDiff?(file)
                },
                onConfirm: { rollbackConversationToo in
                    let filesOnly = !rollbackConversationToo
                    if let onRollbackTurnFiles = agentWorkspace.onRollbackTurnFiles {
                        onRollbackTurnFiles(target.threadID, target.turn.id, filesOnly)
                    } else {
                        agentWorkspace.onRollbackCheckpoint?(target.threadID, target.turn.id, filesOnly)
                    }
                }
            )
        }
    }
}

extension RootView {
    /// The file a dropped item stands for.
    @MainActor
    static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}
