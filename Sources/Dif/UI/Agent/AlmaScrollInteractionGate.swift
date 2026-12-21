import AppKit
import Foundation
import SwiftUI

/// Cursor-refresh participant notified by `AlmaScrollInteractionGate` once scrolling settles.
@MainActor
protocol AlmaScrollGatedCursorTarget: AnyObject {
    func scrollGateDidSettleCursorRefresh()
}

/// Weak-reference registry for `AlmaScrollGatedCursorTarget` instances with automatic dead-entry pruning.
@MainActor
private final class WeakCursorTargetTable {
    private struct Entry {
        weak var target: (any AlmaScrollGatedCursorTarget)?
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var insertionsSincePrune: Int = 0

    func register(_ target: any AlmaScrollGatedCursorTarget) {
        entries[ObjectIdentifier(target)] = Entry(target: target)
        insertionsSincePrune += 1
        if insertionsSincePrune >= 64 {
            insertionsSincePrune = 0
            pruneDeadEntries()
        }
    }

    func unregister(_ target: any AlmaScrollGatedCursorTarget) {
        let id = ObjectIdentifier(target)
        guard let entry = entries[id] else { return }
        if let existing = entry.target {
            if (existing as AnyObject) === (target as AnyObject) {
                entries.removeValue(forKey: id)
            }
        } else {
            entries.removeValue(forKey: id)
        }
    }

    func collectLiveAndPrune() -> [any AlmaScrollGatedCursorTarget] {
        guard !entries.isEmpty else { return [] }
        var live: [any AlmaScrollGatedCursorTarget] = []
        live.reserveCapacity(entries.count)
        var deadIDs: [ObjectIdentifier] = []
        for (id, entry) in entries {
            if let target = entry.target {
                live.append(target)
            } else {
                deadIDs.append(id)
            }
        }
        for id in deadIDs {
            entries.removeValue(forKey: id)
        }
        insertionsSincePrune = 0
        return live
    }

    private func pruneDeadEntries() {
        guard !entries.isEmpty else { return }
        var deadIDs: [ObjectIdentifier] = []
        for (id, entry) in entries where entry.target == nil {
            deadIDs.append(id)
        }
        for id in deadIDs {
            entries.removeValue(forKey: id)
        }
    }
}

/// Non-observable scroll interaction gate that tracks active scrolling on a timeline
/// without triggering SwiftUI observation invalidation cascades.
@MainActor
final class AlmaScrollInteractionGate {
    /// 全局快路径：只要任意聊天时间线处于滚动活跃期即为 true（O(1) 零开销读取）。
    private static var activeScrollGateCount: Int = 0
    static var isAnyTimelineScrolling: Bool { activeScrollGateCount > 0 }

    private static let globalCursorTargets = WeakCursorTargetTable()

    /// 全局弱引用光标目标表，方便深层 AppKit 文本/表格视图在滚停后统一刷新 cursorRects。
    static func registerGlobalCursorTarget(_ target: any AlmaScrollGatedCursorTarget) {
        globalCursorTargets.register(target)
    }

    static func unregisterGlobalCursorTarget(_ target: any AlmaScrollGatedCursorTarget) {
        globalCursorTargets.unregister(target)
    }

    private static func decrementActiveScrollGateCount() {
        activeScrollGateCount = max(0, activeScrollGateCount - 1)
    }

    private(set) var isScrollActive: Bool = false
    var onScrollBegan: (() -> Void)?
    var onScrollSettled: (() -> Void)?

    private let settleDelayMs: Int
    private var continuousTokens: Set<String> = []
    private let cursorTargets = WeakCursorTargetTable()
    private var settleGeneration: UInt64 = 0
    private nonisolated(unsafe) var settleWorkItem: DispatchWorkItem?
    private nonisolated(unsafe) var isActiveForDeinit: Bool = false

    init(settleDelayMs: Int = 130) {
        self.settleDelayMs = max(0, settleDelayMs)
    }

    deinit {
        settleWorkItem?.cancel()
        settleWorkItem = nil
        if isActiveForDeinit {
            isActiveForDeinit = false
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    AlmaScrollInteractionGate.decrementActiveScrollGateCount()
                }
            } else {
                Task { @MainActor in
                    AlmaScrollInteractionGate.decrementActiveScrollGateCount()
                }
            }
        }
    }

    func beginContinuousScroll(token: String) {
        continuousTokens.insert(token)
        cancelSettleTimer()
        activateScrollIfNeeded()
    }

    func endContinuousScroll(token: String) {
        let removed = continuousTokens.remove(token) != nil
        guard isScrollActive else { return }
        if continuousTokens.isEmpty && (removed || settleWorkItem == nil) {
            scheduleSettleTimer()
        }
    }

    func noteScrollImpulse() {
        activateScrollIfNeeded()
        if isScrollActive && continuousTokens.isEmpty {
            scheduleSettleTimer()
        }
    }

    func resetImmediately() {
        continuousTokens.removeAll()
        cancelSettleTimer()
        guard isScrollActive else { return }
        isScrollActive = false
        isActiveForDeinit = false
        Self.decrementActiveScrollGateCount()
    }

    func registerCursorTarget(_ target: any AlmaScrollGatedCursorTarget) {
        cursorTargets.register(target)
    }

    func unregisterCursorTarget(_ target: any AlmaScrollGatedCursorTarget) {
        cursorTargets.unregister(target)
    }

    private func activateScrollIfNeeded() {
        guard !isScrollActive else { return }
        isScrollActive = true
        isActiveForDeinit = true
        Self.activeScrollGateCount += 1
        DelayedHoverTooltipPresenter.shared.hideAll()
        onScrollBegan?()
    }

    private func cancelSettleTimer() {
        settleGeneration &+= 1
        settleWorkItem?.cancel()
        settleWorkItem = nil
    }

    private func scheduleSettleTimer() {
        settleGeneration &+= 1
        let expectedGeneration = settleGeneration
        settleWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.handleSettleTimerFired(expectedGeneration: expectedGeneration)
            }
        }
        settleWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(settleDelayMs),
            execute: workItem
        )
    }

    private func handleSettleTimerFired(expectedGeneration: UInt64) {
        guard settleGeneration == expectedGeneration else { return }
        settleWorkItem = nil
        guard continuousTokens.isEmpty, isScrollActive else { return }
        isScrollActive = false
        isActiveForDeinit = false
        Self.decrementActiveScrollGateCount()
        onScrollSettled?()
        notifyCursorTargetsDidSettle()
    }

    private func notifyCursorTargetsDidSettle() {
        let instanceTargets = cursorTargets.collectLiveAndPrune()
        var notifiedIDs: Set<ObjectIdentifier> = []
        if !instanceTargets.isEmpty {
            notifiedIDs.reserveCapacity(instanceTargets.count)
            for target in instanceTargets {
                notifiedIDs.insert(ObjectIdentifier(target))
                target.scrollGateDidSettleCursorRefresh()
            }
        }
        if Self.activeScrollGateCount == 0 {
            let globalTargets = Self.globalCursorTargets.collectLiveAndPrune()
            for target in globalTargets where !notifiedIDs.contains(ObjectIdentifier(target)) {
                target.scrollGateDidSettleCursorRefresh()
            }
        }
    }
}

/// Non-observable persistence store that retains user-driven expand/collapse state
/// across virtual timeline cell recycling.
@MainActor
final class AlmaTimelineRowStateStore {
    struct ActivityClusterState: Equatable, Sendable {
        var selectedPhaseIndex: Int? = nil
        var showTimelineView: Bool = false
        var userInteracted: Bool = false
        var overflowPinned: Bool = false
        var toggledToolIDs: [String: Bool] = [:]
        var toolShowOutputByRowID: [String: Bool] = [:]
        var userCollapsedDuringHold: Bool = false
    }

    struct UserBubbleState: Equatable, Sendable {
        var showFullPrompt: Bool = false
        var isLongTextExpanded: Bool = false
    }

    var activityStatesByClusterID: [String: ActivityClusterState] = [:]
    var userBubbleStatesByKey: [String: UserBubbleState] = [:]
    var changedFilesShowAllByTurnID: [UUID: Bool] = [:]
    var runtimeRequestExpandedByID: [String: Bool] = [:]
    var mermaidShowSourceByKey: [String: Bool] = [:]
    var codeBlockSoftWrapByKey: [String: Bool] = [:]
    var panelActivityExpandedByID: [String: Bool] = [:]
    var panelThinkingExpandedByID: [String: Bool] = [:]
    var panelToolExpandedByID: [String: Bool] = [:]
    var panelToolShowOutputByID: [String: Bool] = [:]

    init() {}

    func clearAll() {
        activityStatesByClusterID.removeAll()
        userBubbleStatesByKey.removeAll()
        changedFilesShowAllByTurnID.removeAll()
        runtimeRequestExpandedByID.removeAll()
        mermaidShowSourceByKey.removeAll()
        codeBlockSoftWrapByKey.removeAll()
        panelActivityExpandedByID.removeAll()
        panelThinkingExpandedByID.removeAll()
        panelToolExpandedByID.removeAll()
        panelToolShowOutputByID.removeAll()
    }
}

/// Non-observable coordinator bridged across virtual timeline cells so activity/tool collapse
/// clicks and auto-collapses can register their header anchor with `AlmaVirtualTimelineController`
/// before cell height shrinks in the same RunLoop frame (zero SwiftUI view-tree invalidation).
@MainActor
final class AlmaTimelineCollapseCoordinator {
    struct PendingAnchor: Equatable, Sendable {
        let clusterID: String
        let rowKey: String?
        let headerLocalMinY: CGFloat
        let isUserInitiated: Bool
        let armedAt: CFTimeInterval
        let expiresAt: CFTimeInterval
    }

    var onCollapseIntent: ((PendingAnchor) -> Void)?

    init() {}

    func noteWillCollapse(
        clusterID: String,
        rowKey: String? = nil,
        headerLocalMinY: CGFloat = 0,
        isUserInitiated: Bool,
        windowSeconds: CFTimeInterval = 0.45
    ) {
        let now = CACurrentMediaTime()
        onCollapseIntent?(PendingAnchor(
            clusterID: clusterID,
            rowKey: rowKey,
            headerLocalMinY: max(0, headerLocalMinY),
            isUserInitiated: isUserInitiated,
            armedAt: now,
            expiresAt: now + max(0.05, windowSeconds)
        ))
    }
}

// MARK: - SwiftUI Environment & Scroll-Gated Hover

private struct AlmaScrollInteractionGateKey: EnvironmentKey {
    static let defaultValue: AlmaScrollInteractionGate? = nil
}

private struct AlmaTimelineRowStateStoreKey: EnvironmentKey {
    static let defaultValue: AlmaTimelineRowStateStore? = nil
}

private struct AlmaTimelineCollapseCoordinatorKey: EnvironmentKey {
    static let defaultValue: AlmaTimelineCollapseCoordinator? = nil
}

private struct AlmaTimelineCellRowKeyKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var almaScrollInteractionGate: AlmaScrollInteractionGate? {
        get { self[AlmaScrollInteractionGateKey.self] }
        set { self[AlmaScrollInteractionGateKey.self] = newValue }
    }

    var almaTimelineRowStateStore: AlmaTimelineRowStateStore? {
        get { self[AlmaTimelineRowStateStoreKey.self] }
        set { self[AlmaTimelineRowStateStoreKey.self] = newValue }
    }

    var almaTimelineCollapseCoordinator: AlmaTimelineCollapseCoordinator? {
        get { self[AlmaTimelineCollapseCoordinatorKey.self] }
        set { self[AlmaTimelineCollapseCoordinatorKey.self] = newValue }
    }

    var almaTimelineCellRowKey: String? {
        get { self[AlmaTimelineCellRowKeyKey.self] }
        set { self[AlmaTimelineCellRowKeyKey.self] = newValue }
    }
}

private struct AlmaScrollGatedHoverModifier: ViewModifier {
    @Environment(\.almaScrollInteractionGate) private var scrollGate
    let perform: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onHover { hovering in
            if hovering,
               scrollGate?.isScrollActive == true || AlmaScrollInteractionGate.isAnyTimelineScrolling {
                return
            }
            perform(hovering)
        }
    }
}

extension View {
    func almaScrollGatedHover(_ perform: @escaping (Bool) -> Void) -> some View {
        modifier(AlmaScrollGatedHoverModifier(perform: perform))
    }
}
