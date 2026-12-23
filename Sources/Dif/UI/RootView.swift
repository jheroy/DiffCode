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
    let rightPaneReferenceWidth: CGFloat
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
        let rightPaneMinPrimary = min(320.0, max(180.0, centerRemaining * 0.45))
        let minPrimaryWidth = hasRightAgentPane
            ? rightPaneMinPrimary
            : min(320.0, centerRemaining)
        let availableForAgent = centerRemaining - rightPaneMinPrimary - IslandStyle.gap
        let effectiveLowerBound = min(Settings.agentPaneRange.lowerBound, max(180.0, availableForAgent))
        let maxAgentPaneWidth = max(
            effectiveLowerBound,
            min(Settings.agentPaneRange.upperBound, availableForAgent)
        )
        let rightPaneReferenceWidth = min(settings.agentPaneWidth, maxAgentPaneWidth)
        let rightColumnsWidth: CGFloat = hasRightAgentPane
            ? (IslandStyle.gap + rightPaneReferenceWidth)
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
            rightPaneReferenceWidth: rightPaneReferenceWidth,
            hasRightAgentPane: hasRightAgentPane,
            primaryPaneCenterX: primaryPaneCenterX
        )
    }
}

private struct EdgeClipShape: Shape {
    let horizontalBleed: CGFloat
    let verticalBleed: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: -horizontalBleed, dy: -verticalBleed))
    }
}

/// Width-animating horizontal reveal transition for sidebars so opening and closing push adjacent columns
/// smoothly without overlapping neighboring panes or snapping at the end of removal.
private struct HorizontalColumnTransition: Transition {
    let width: CGFloat
    let edge: HorizontalEdge
    var enabled: Bool = true

    func body(content: Content, phase: TransitionPhase) -> some View {
        let isIdentity = phase.isIdentity || !enabled
        content
            .fixedSize(horizontal: true, vertical: false)
            .geometryGroup()
            .frame(
                width: isIdentity ? max(0, width) : 0,
                alignment: edge == .leading ? .trailing : .leading
            )
            .clipShape(EdgeClipShape(horizontalBleed: 0, verticalBleed: 24))
            .opacity(isIdentity ? 1 : 0)
    }
}

private struct RootAgentOverlayGeometry {
    let preCoverCenterWidth: CGFloat
    let terminalCeiling: CGFloat
    let resolvedTerminalHeight: CGFloat
    let agentTargetRect: CGRect

    @MainActor
    static func compute(
        proxySize: CGSize,
        layout: PrimaryWorkspaceColumnsLayout,
        store: AppStore,
        isAgentReplacingViewer: Bool
    ) -> RootAgentOverlayGeometry {
        let settings = store.settings
        let leftColumnsWidth = layout.activeSidebarWidth + layout.activeListWidth
        let rightPaneWidth = layout.rightPaneReferenceWidth
        let preCoverCenterWidth = max(0, proxySize.width - leftColumnsWidth - IslandStyle.gap - rightPaneWidth)
        let hasTerminal = store.terminalPanelProject != nil && store.terminals.isVisible
        let minSidebarHeight = SidebarView.minimumHeight(titlebar: store.titlebarHeight)
        let rawTerminalCeiling = Double(proxySize.height) - Double(minSidebarHeight) - Double(IslandStyle.gap)
        let terminalCeiling = CGFloat(max(120.0, rawTerminalCeiling))
        let resolvedTerminalHeight: CGFloat = hasTerminal
            ? CGFloat(min(settings.terminalHeight, Double(terminalCeiling))).rounded(.down)
            : 0
        let centerTopHeight: CGFloat = hasTerminal
            ? max(0, proxySize.height - IslandStyle.gap - resolvedTerminalHeight)
            : proxySize.height
        let rightAgentRect = CGRect(
            x: max(0, proxySize.width - rightPaneWidth),
            y: 0,
            width: rightPaneWidth,
            height: proxySize.height
        )
        let replaceAgentRect = CGRect(
            x: leftColumnsWidth,
            y: 0,
            width: max(0, proxySize.width - leftColumnsWidth),
            height: centerTopHeight
        )
        return RootAgentOverlayGeometry(
            preCoverCenterWidth: preCoverCenterWidth,
            terminalCeiling: terminalCeiling,
            resolvedTerminalHeight: resolvedTerminalHeight,
            agentTargetRect: isAgentReplacingViewer ? replaceAgentRect : rightAgentRect
        )
    }
}

struct RootView: View {
    var onWorkspaceSizeChangeForTesting: ((CGSize) -> Void)? = nil
    @Environment(AppStore.self) private var store
    @State private var dropTargeted = false
    @State private var mainAgentHostPool = AgentTimelineHostPool()
    @State private var workspaceSize: CGSize = .zero

    private var effectiveWorkspaceSize: CGSize {
        if workspaceSize.width > 0 && workspaceSize.height > 0 {
            return workspaceSize
        }
        if let bounds = store.window?.contentView?.bounds.size, bounds.width > 0, bounds.height > 0 {
            let inset = IslandStyle.outerPadding * 2
            return CGSize(width: max(0, bounds.width - inset), height: max(0, bounds.height - inset))
        }
        return .zero
    }

    var body: some View {
        @Bindable var settings = store.settings
        @Bindable var agentWorkspace = store.agentWorkspace
        let hasIntegratedAgentPane = !AppEnvironment.isAppStore
            && store.agentPaneVisible
            && settings.agentLayoutMode != .detachedWindow
        let isAgentReplacingViewer = hasIntegratedAgentPane && settings.agentLayoutMode == .replaceViewer
        let coverDirection = store.agentLayoutCoverDirection
        // Read visibility directly in `body` so SwiftUI always invalidates
        // `RootView` synchronously without relying on a `GeometryReader` layout pass.
        let _ = (
            store.terminals.isVisible,
            store.terminalPanelProject?.id,
            store.sidebarVisible,
            store.isProjectListShown,
            store.currentProject?.id,
            store.gitMissing
        )
        ZStack(alignment: .top) {
            Color.clear
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { newSize in
                    if workspaceSize != newSize {
                        workspaceSize = newSize
                        onWorkspaceSizeChangeForTesting?(newSize)
                    }
                }
                .overlay(alignment: .topLeading) {
                    workspaceColumns(
                        proxySize: effectiveWorkspaceSize,
                        settings: settings,
                        hasIntegratedAgentPane: hasIntegratedAgentPane,
                        isAgentReplacingViewer: isAgentReplacingViewer,
                        coverDirection: coverDirection
                    )
                }
                .padding(IslandStyle.outerPadding)

            RootMergeOverlay()
            RootPopupOverlay()
            RootImageLightboxOverlay()
            RootTopNotificationsOverlay(hasIntegratedAgentPane: hasIntegratedAgentPane)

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
            (settings.panelLiquidGlass
                ? Color(NSColor.dyn(0xECEFF5, 0x0B0C0F, lightAlpha: 0.52, darkAlpha: 0.64))
                : Color.difIslandFrame)
            WindowDragArea()
        }
        .environment(\.panelLiquidGlassEnabled, settings.panelLiquidGlass)
        .environment(\.almaLiquidGlassEnabled, settings.agentContentLiquidGlass)
        .environment(\.keepGlassWhenInactive, settings.panelLiquidGlass && settings.keepGlassWhenInactive)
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
                files: target.files,
                repoRootPath: target.repoRootPath,
                includesSubsequentTurnChanges: target.includesSubsequentTurnChanges,
                initialRollbackConversationToo: target.rollbackConversationToo,
                onOpenFileDiff: { file in
                    let scope = TurnChangesScope(
                        title: L("Turn \(target.turnNumber) Changes", "第 \(target.turnNumber) 轮变更"),
                        files: target.files,
                        repoRootPath: target.repoRootPath
                    )
                    agentWorkspace.onOpenTurnChangedFileDiff?(file, scope)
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
        .sheet(
            item: Binding<SkillExtractionErrorSheetPresentation?>(
                get: {
                    guard let presentation = agentWorkspace.activeSkillExtractionErrorPresentation,
                          !presentation.presentInDetachedWindow else {
                        return nil
                    }
                    return presentation
                },
                set: { (newValue: SkillExtractionErrorSheetPresentation?) in
                    if newValue == nil {
                        if agentWorkspace.activeSkillExtractionErrorPresentation?.presentInDetachedWindow == false {
                            agentWorkspace.activeSkillExtractionErrorPresentation = nil
                        }
                    } else {
                        agentWorkspace.activeSkillExtractionErrorPresentation = newValue
                    }
                }
            )
        ) { presentation in
            SkillExtractionErrorDetailSheet(detail: presentation.detail)
        }
    }
}

extension RootView {
    @ViewBuilder
    private func workspaceColumns(
        proxySize: CGSize,
        settings: Settings,
        hasIntegratedAgentPane: Bool,
        isAgentReplacingViewer: Bool,
        coverDirection: AppStore.AgentLayoutCoverDirection?
    ) -> some View {
        @Bindable var settings = settings
        let currentWindowWidth = CGFloat(proxySize.width) + CGFloat(IslandStyle.outerPadding * 2)
        let layout = PrimaryWorkspaceColumnsLayout.compute(windowWidth: currentWindowWidth, store: store)
        let showMainViewerUnderlay = !isAgentReplacingViewer || coverDirection == .toReplaceViewer
        let overlayGeo = RootAgentOverlayGeometry.compute(
            proxySize: proxySize,
            layout: layout,
            store: store,
            isAgentReplacingViewer: isAgentReplacingViewer
        )

        ZStack(alignment: .topLeading) {
            HStack(alignment: .top, spacing: 0) {
                if layout.showSidebarSlot {
                    let animatingSidebar = layout.sidebarFraction != nil
                    HStack(spacing: 0) {
                        SidebarView()
                            .frame(width: settings.sidebarWidth)
                        ResizeHandle(width: $settings.sidebarWidth, range: Settings.sidebarRange, islandGap: true) { settings.save() }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(width: animatingSidebar ? layout.activeSidebarWidth : nil, alignment: .leading)
                    .opacity(layout.sidebarFraction.map { 0.25 + 0.75 * $0 } ?? 1)
                    .transition(HorizontalColumnTransition(width: settings.sidebarWidth + IslandStyle.gap, edge: .leading))
                }
                if layout.showListSlot, let project = store.currentProject {
                    let animatingList = layout.listFraction != nil
                    HStack(spacing: 0) {
                        ProjectPanel(project: project)
                            .frame(width: settings.listWidth)
                        ResizeHandle(width: $settings.listWidth, range: 236...620, islandGap: true) { settings.save() }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(
                        width: animatingList ? layout.activeListWidth : nil,
                        alignment: layout.showSidebarSlot ? .trailing : .leading
                    )
                    .opacity(layout.listFraction.map { 0.25 + 0.75 * $0 } ?? 1)
                    .transition(HorizontalColumnTransition(width: settings.listWidth + IslandStyle.gap, edge: .leading))
                }
                // Primary center column: the main file/diff viewer (or welcome/access view) with the
                // integrated terminal stacked directly below it so their widths match.
                VStack(spacing: 0) {
                    primaryCenterUnderlay(
                        showMainViewerUnderlay: showMainViewerUnderlay,
                        isAgentReplacingViewer: isAgentReplacingViewer,
                        coverDirection: coverDirection,
                        preCoverCenterWidth: overlayGeo.preCoverCenterWidth
                    )
                    if let project = store.terminalPanelProject, store.terminals.isVisible {
                        // Keep enough height above the terminals for the viewer header and a usable code strip.
                        HorizontalResizeHandle(
                            height: $settings.terminalHeight,
                            range: 120...Double(overlayGeo.terminalCeiling),
                            islandGap: true
                        ) { settings.save() }
                        TerminalPanel(project: project)
                            .frame(height: overlayGeo.resolvedTerminalHeight)
                            .islandCard(background: .difWindow)
                    }
                }
                .frame(minWidth: layout.minPrimaryWidth, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)

                if layout.hasRightAgentPane {
                    HStack(spacing: 0) {
                        ResizeHandle(
                            width: $settings.agentPaneWidth,
                            range: Settings.agentPaneRange.lowerBound...max(Settings.agentPaneRange.lowerBound, layout.maxAgentPaneWidth),
                            islandGap: true,
                            invertDirection: true
                        ) {
                            settings.save()
                        }
                        Color.clear
                            .frame(width: layout.rightPaneReferenceWidth)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .transition(
                        HorizontalColumnTransition(
                            width: layout.rightPaneReferenceWidth + IslandStyle.gap,
                            edge: .trailing,
                            enabled: coverDirection == nil
                        )
                    )
                }
            }
            // Never taller than the window, nor wider than it. Whatever cannot shrink that far is cut at the
            // bottom or the right, rather than pushing other columns off the window.
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)

            if hasIntegratedAgentPane {
                let targetRect = overlayGeo.agentTargetRect
                AgentWorkspaceView(viewModel: store.agentWorkspace, externalHostPool: mainAgentHostPool)
                    .frame(width: max(0, targetRect.width), height: max(0, targetRect.height))
                    .islandCard(background: .difWindow)
                    .geometryGroup()
                    .offset(x: targetRect.minX, y: targetRect.minY)
                    .zIndex(2)
                    .transition(
                        settings.agentLayoutMode == .replaceViewer
                            ? .identity
                            : .move(edge: .trailing).combined(with: .opacity)
                    )
            }
        }
    }

    @ViewBuilder
    private func primaryCenterUnderlay(
        showMainViewerUnderlay: Bool,
        isAgentReplacingViewer: Bool,
        coverDirection: AppStore.AgentLayoutCoverDirection?,
        preCoverCenterWidth: CGFloat
    ) -> some View {
        Group {
            if store.gitMissing {
                GitMissingView()
                    .islandCard(background: .difWindow)
            } else if let project = store.currentProject {
                if project.needsAccess {
                    AccessNeededView(project: project)
                        .islandCard(background: .difWindow)
                } else if showMainViewerUnderlay {
                    ViewerPanel(project: project)
                        .islandCard(background: .difWindow)
                } else {
                    Color.clear
                }
            } else if showMainViewerUnderlay {
                WelcomeView()
                    .islandCard(background: .difWindow)
            } else {
                Color.clear
            }
        }
        .frame(
            width: coverDirection == .toReplaceViewer ? preCoverCenterWidth : nil,
            alignment: .leading
        )
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .overlay {
            if showMainViewerUnderlay, coverDirection == .toReplaceViewer {
                Color.black
                    .opacity(isAgentReplacingViewer ? 0.14 : 0)
                    .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(!isAgentReplacingViewer)
        .accessibilityHidden(isAgentReplacingViewer)
    }

    /// The file a dropped item stands for.
    @MainActor
    static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

private struct RootMergeOverlay: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if let session = store.mergeSession {
            ThreeWayMergeView(session: session)
                .zIndex(5)
        }
    }
}

private struct RootPopupOverlay: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        if let popup = store.popup {
            PopupLayer(popup: popup)
                .transition(.opacity.animation(.easeOut(duration: 0.1)))
                .zIndex(10)
        }
    }
}

private struct RootImageLightboxOverlay: View {
    @Environment(AppStore.self) private var store

    var body: some View {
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
    }
}

struct RootTopNotificationsOverlay: View {
    @Environment(AppStore.self) private var store
    let hasIntegratedAgentPane: Bool

    static func shouldSurfaceBannerInRootOverlay(
        isAppStore: Bool,
        hasIntegratedAgentPane: Bool,
        hasMergeSession: Bool,
        hasPopup: Bool,
        agentLayoutMode: AgentWorkspaceLayoutMode,
        isDetachedAgentWindowVisible: Bool,
        isDetachedAgentWindowOccluded: Bool = false,
        isMainWindowKey: Bool = false
    ) -> Bool {
        guard !isAppStore else {
            return false
        }
        if hasIntegratedAgentPane {
            // When the integrated pane is covered by a full-window merge or popup overlay,
            // surface the banner on top so it is never hidden underneath.
            return hasMergeSession || hasPopup
        }
        if agentLayoutMode == .detachedWindow {
            return !isDetachedAgentWindowVisible || isDetachedAgentWindowOccluded || isMainWindowKey
        }
        return true
    }

    var body: some View {
        let canSurfaceBanners = Self.shouldSurfaceBannerInRootOverlay(
            isAppStore: AppEnvironment.isAppStore,
            hasIntegratedAgentPane: hasIntegratedAgentPane,
            hasMergeSession: store.mergeSession != nil,
            hasPopup: store.popup != nil,
            agentLayoutMode: store.settings.agentLayoutMode,
            isDetachedAgentWindowVisible: store.isDetachedAgentWindowVisible,
            isDetachedAgentWindowOccluded: store.isDetachedAgentWindowOccluded,
            isMainWindowKey: store.isMainWindowKey
        )
        let showGuestRiskBanner = canSurfaceBanners && store.agentWorkspace.activeGuestRiskAlert != nil
        let showAttentionBanner = canSurfaceBanners && store.agentWorkspace.activeSessionAttentionAlert != nil
        if showGuestRiskBanner || showAttentionBanner || store.toast != nil {
            VStack(spacing: 8) {
                if showGuestRiskBanner {
                    AgentGuestRiskAlertBanner(viewModel: store.agentWorkspace, forceShowViewButton: true)
                        .frame(maxWidth: 680)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if showAttentionBanner {
                    AgentSessionAttentionBanner(viewModel: store.agentWorkspace)
                        .frame(maxWidth: 680)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let toast = store.toast {
                    AutoDismissToastCapsule(
                        message: toast,
                        action: store.toastAction,
                        duration: store.toastDuration,
                        fontSize: 12.5,
                        verticalPadding: 8,
                        onDismiss: { store.dismissToast() }
                    )
                    .id(store.toastID)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.top, IslandStyle.outerPadding + store.titlebarHeight + 4)
            .zIndex(20)
        }
    }
}
