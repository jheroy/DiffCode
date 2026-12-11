import SwiftUI

/// Pure presentation summary derived from a turn's `AgentTaskStep` list for UI display and unit testing.
struct AgentTaskStepsSummary: Equatable, Sendable {
    let steps: [AgentTaskStep]
    let doneCount: Int
    let skippedCount: Int
    let failedCount: Int
    let inProgressCount: Int
    let totalCount: Int
    let activeStep: AgentTaskStep?
    let progressFraction: Double
    let isAllCompleted: Bool
    let hasFailure: Bool

    init(steps: [AgentTaskStep]) {
        self.steps = steps
        let done = steps.filter { $0.status == .done }.count
        let skipped = steps.filter { $0.status == .skipped }.count
        let failed = steps.filter { $0.status == .failed }.count
        let inProgress = steps.filter { $0.status == .inProgress }.count
        self.doneCount = done
        self.skippedCount = skipped
        self.failedCount = failed
        self.inProgressCount = inProgress
        self.totalCount = steps.count
        self.activeStep = steps.first(where: { $0.status == .inProgress })
            ?? steps.first(where: { $0.status == .failed })
            ?? steps.first(where: { $0.status == .pending })
        self.progressFraction = steps.isEmpty ? 0 : min(1.0, max(0.0, Double(done) / Double(steps.count)))
        self.isAllCompleted = !steps.isEmpty && steps.allSatisfy { $0.status == .done || $0.status == .skipped }
        self.hasFailure = failed > 0
    }

    var headlineText: String {
        if let active = activeStep {
            return active.title
        }
        if isAllCompleted {
            return L("All tasks completed", "所有步骤已完成")
        }
        return L("Task Progress", "任务进度")
    }
}

struct AgentTaskStepsBottomInsetState: Equatable {
    var height: CGFloat = 0
    private var currentThreadID: UUID? = nil
    private var heightOwnerThreadID: UUID? = nil
    private var animationTokensByThreadID: [UUID: Int] = [:]
    private var nilThreadAnimationToken: Int = 0

    var animationToken: Int {
        if let currentThreadID {
            return animationTokensByThreadID[currentThreadID] ?? 0
        }
        return nilThreadAnimationToken
    }

    mutating func syncThread(_ threadID: UUID?) {
        if currentThreadID != threadID {
            currentThreadID = threadID
            if height <= 0.5 {
                heightOwnerThreadID = threadID
            }
        }
    }

    mutating func updateHeight(_ newHeight: CGFloat, threadID: UUID?) {
        let clamped = max(0, newHeight)
        let isSameThread = (heightOwnerThreadID == threadID)
        currentThreadID = threadID
        heightOwnerThreadID = threadID
        if abs(clamped - height) > 0.5 {
            height = clamped
            if isSameThread {
                if let threadID {
                    animationTokensByThreadID[threadID, default: 0] &+= 1
                } else {
                    nilThreadAnimationToken &+= 1
                }
            }
        }
    }
}

/// Floating Liquid Glass task-progress overlay anchored above the composer without shifting timeline layout.
struct AgentTaskStepsOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender

    let threadID: UUID?
    let turnID: UUID?
    let steps: [AgentTaskStep]
    let isTurnActive: Bool
    let containerWidth: CGFloat
    let containerHeight: CGFloat
    let chatWidthMode: AgentChatWidthMode
    let composerDockHeight: CGFloat
    var horizontalInsetsOverride: (leading: Double, trailing: Double)? = nil
    var useMaxContentWidth: Bool = true
    var isCompact: Bool = false
    var onHeightChange: ((CGFloat) -> Void)? = nil

    @State private var isExpanded = false
    @State private var dismissedTurnKeys: Set<String> = []
    @State private var cardHeight: CGFloat = 0

    private var dark: Bool { colorScheme == .dark }

    private var turnKey: String? {
        guard let threadID, let turnID else { return nil }
        return "\(threadID.uuidString):\(turnID.uuidString)"
    }

    private var stepsFingerprint: String {
        steps.map { "\($0.id)|\($0.status.rawValue)|\($0.title)|\($0.priority?.rawValue ?? "")" }
            .joined(separator: "\n")
    }

    private var isDismissed: Bool {
        guard let turnKey else { return false }
        return dismissedTurnKeys.contains(turnKey)
    }

    static func shouldDisplay(steps: [AgentTaskStep], isDismissed: Bool) -> Bool {
        let summary = AgentTaskStepsSummary(steps: steps)
        return !summary.steps.isEmpty && !isDismissed && !summary.isAllCompleted
    }

    private var shouldShow: Bool {
        Self.shouldDisplay(steps: steps, isDismissed: isDismissed)
    }

    var body: some View {
        let summary = AgentTaskStepsSummary(steps: steps)
        let insets = horizontalInsetsOverride
            ?? chatWidthMode.resolvedHorizontalInsets(for: Double(containerWidth > 1 ? containerWidth : 1000))
        let modeMax = useMaxContentWidth ? chatWidthMode.maxContentWidthPoints.map { CGFloat($0) } : nil
        let safeContainerWidth = containerWidth > 1 ? containerWidth : 600
        let targetColumnWidth: CGFloat? = useMaxContentWidth
            ? (modeMax.map { min(safeContainerWidth, $0) } ?? safeContainerWidth)
            : nil
        let bottomPadding = max(10, composerDockHeight + (isCompact ? 6 : 8))
        let maxListHeight = max(110, min(220, (containerHeight > 1 ? containerHeight : 500) * 0.36))

        Group {
            if shouldShow {
                overlayCard(summary: summary, maxListHeight: maxListHeight)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { newHeight in
                        if abs(newHeight - cardHeight) > 0.5 {
                            cardHeight = newHeight
                            onHeightChange?(newHeight)
                        }
                    }
                    .padding(.leading, CGFloat(insets.leading))
                    .padding(.trailing, CGFloat(insets.trailing))
                    .frame(width: targetColumnWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: modeMax != nil ? .center : .leading)
                    .padding(.bottom, bottomPadding)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.almaEaseOut(duration: 0.20), value: shouldShow)
        .onChange(of: shouldShow) { _, visible in
            if !visible && cardHeight != 0 {
                cardHeight = 0
                onHeightChange?(0)
            }
        }
        .onDisappear {
            if cardHeight != 0 {
                cardHeight = 0
                onHeightChange?(0)
            }
        }
        .onChange(of: threadID) { _, _ in
            isExpanded = false
        }
        .onChange(of: turnID) { _, _ in
            isExpanded = false
        }
        .onChange(of: stepsFingerprint) { _, _ in
            if isTurnActive, let turnKey {
                dismissedTurnKeys.remove(turnKey)
            }
        }
    }

    @ViewBuilder
    private func overlayCard(summary: AgentTaskStepsSummary, maxListHeight: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: isCompact ? 12 : 13, style: .continuous)
        let accentColor: Color = summary.hasFailure
            ? .difRemoved
            : (summary.isAllCompleted ? .difAdded : .difAccent)

        VStack(alignment: .leading, spacing: 0) {
            headerRow(summary: summary, accentColor: accentColor)

            AlmaCollapsibleContent(isExpanded: isExpanded) {
                VStack(alignment: .leading, spacing: 0) {
                    Rectangle()
                        .fill(Color.difHairline.opacity(0.65))
                        .frame(height: 1)

                    if summary.steps.count > 7 {
                        ScrollView(.vertical, showsIndicators: true) {
                            stepsList(summary.steps)
                        }
                        .frame(height: min(CGFloat(summary.steps.count) * UI.s(26) + 10, maxListHeight))
                    } else {
                        stepsList(summary.steps)
                    }
                }
            }
        }
        .background {
            progressFillBackground(summary: summary)
        }
        .modifier(FloatingTaskGlassModifier(
            shape: shape,
            accentColor: accentColor,
            isDark: dark,
            isSnapshotRender: isSnapshotRender
        ))
    }

    private func progressFillBackground(summary: AgentTaskStepsSummary) -> some View {
        let fraction = CGFloat(summary.progressFraction)
        let fillColor: Color = summary.hasFailure ? .difRemoved : .difAdded

        return GeometryReader { geo in
            let fillWidth = max(0, geo.size.width * fraction)
            LinearGradient(
                colors: [
                    fillColor.opacity(dark ? 0.14 : 0.10),
                    fillColor.opacity(dark ? 0.24 : 0.18),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .overlay(alignment: .trailing) {
                if fraction > 0 && fraction < 1 {
                    Rectangle()
                        .fill(fillColor.opacity(dark ? 0.36 : 0.26))
                        .frame(width: 1)
                }
            }
            .frame(width: fillWidth, height: geo.size.height)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            .animation(.almaEaseOut(duration: 0.24), value: summary.progressFraction)
        }
        .allowsHitTesting(false)
    }

    private func headerRow(summary: AgentTaskStepsSummary, accentColor: Color) -> some View {
        HStack(spacing: 7) {
            Button {
                withAnimation(.almaDisclosureSpring) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    leadingSummaryIcon(summary: summary, accentColor: accentColor)
                        .frame(width: UI.s(14), height: UI.s(14))

                    Text(summary.headlineText)
                        .font(.ui(size: isCompact ? 11 : 11.5, weight: .semibold))
                        .foregroundStyle(Color.difText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 6)

                    Text("\(summary.doneCount)/\(summary.totalCount)")
                        .font(.ui(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(summary.isAllCompleted ? Color.difAdded : Color.difText2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(accentColor.opacity(dark ? 0.16 : 0.11))
                        )

                    AlmaCollapsibleChevron(isExpanded: isExpanded, size: 8.5)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .difHelp(isExpanded
                ? L("Collapse task checklist", "收起任务进度列表")
                : L("Expand all task steps", "展开查看全部任务步骤"))

            Button {
                if let turnKey {
                    withAnimation(.almaEaseOut(duration: 0.20)) {
                        _ = dismissedTurnKeys.insert(turnKey)
                    }
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.ui(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.difText3)
                    .frame(width: UI.s(18), height: UI.s(18))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .difHelp(L("Hide task progress panel", "隐藏任务进度面板"))
        }
        .padding(.horizontal, isCompact ? 9 : 11)
        .padding(.vertical, isCompact ? 6 : 7.5)
    }

    @ViewBuilder
    private func leadingSummaryIcon(summary: AgentTaskStepsSummary, accentColor: Color) -> some View {
        if summary.hasFailure {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(Color.difRemoved)
        } else if summary.isAllCompleted {
            Image(systemName: "checkmark.circle.fill")
                .font(.ui(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difAdded)
        } else if isTurnActive && summary.inProgressCount > 0 {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.48)
        } else {
            Image(systemName: "checklist")
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(accentColor)
        }
    }

    private func stepsList(_ steps: [AgentTaskStep]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                stepRow(index: index, step: step)
            }
        }
        .padding(.horizontal, isCompact ? 9 : 11)
        .padding(.vertical, 8)
    }

    private func stepRow(index: Int, step: AgentTaskStep) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            stepStatusIcon(for: step.status)
                .frame(width: UI.s(13), height: UI.s(13))
                .alignmentGuide(.firstTextBaseline) { d in
                    d[VerticalAlignment.center] + 1
                }

            Text(step.title)
                .font(.ui(size: isCompact ? 11 : 11.5, weight: step.status == .inProgress ? .semibold : .regular))
                .foregroundStyle(stepTextColor(for: step.status))
                .strikethrough(step.status == .skipped, color: Color.difText3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let priority = step.priority {
                priorityBadge(priority)
            }
        }
    }

    @ViewBuilder
    private func stepStatusIcon(for status: AgentTaskStepStatus) -> some View {
        switch status {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(Color.difAdded)
        case .inProgress:
            if isTurnActive {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.42)
            } else {
                Image(systemName: "pause.circle.fill")
                    .font(.ui(size: 11, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
            }
        case .pending:
            Image(systemName: "circle")
                .font(.ui(size: 10.5, weight: .medium))
                .foregroundStyle(Color.difText3.opacity(0.65))
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.ui(size: 10.5, weight: .medium))
                .foregroundStyle(Color.difText3)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(Color.difRemoved)
        }
    }

    private func stepTextColor(for status: AgentTaskStepStatus) -> Color {
        switch status {
        case .inProgress:
            return .difText
        case .pending:
            return .difText2
        case .done:
            return .difText2
        case .skipped:
            return .difText3
        case .failed:
            return .difRemoved
        }
    }

    private func priorityBadge(_ priority: AgentTaskStepPriority) -> some View {
        let color: Color = switch priority {
        case .high: .orange
        case .medium: .difAccent
        case .low: .difText3
        }
        let label: String = switch priority {
        case .high: L("High", "高")
        case .medium: L("Med", "中")
        case .low: L("Low", "低")
        }
        return Text(label)
            .font(.ui(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(dark ? 0.16 : 0.11)))
    }
}

private struct FloatingTaskGlassModifier: ViewModifier {
    @Environment(\.panelLiquidGlassEnabled) private var panelLiquidGlass
    let shape: RoundedRectangle
    let accentColor: Color
    let isDark: Bool
    let isSnapshotRender: Bool

    func body(content: Content) -> some View {
        let tint = isDark
            ? Color(NSColor(hex: 0x171A24, alpha: 0.46))
            : Color(NSColor(hex: 0xF8FAFE, alpha: 0.74))
        let solidFill = isDark
            ? Color(NSColor(hex: 0x252830))
            : Color(NSColor(hex: 0xF8FAFE))
        let border = LinearGradient(
            colors: [
                Color.white.opacity(isDark ? 0.24 : 0.78),
                accentColor.opacity(isDark ? 0.28 : 0.22),
                Color.white.opacity(isDark ? 0.08 : 0.26),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )

        if !panelLiquidGlass {
            content
                .background(shape.fill(solidFill))
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.difHairline, lineWidth: 1))
                .shadow(color: Color.black.opacity(isDark ? 0.24 : 0.08), radius: 10, y: 4)
        } else if #available(macOS 26.0, *), !isSnapshotRender {
            content
                .clipShape(shape)
                .glassEffect(.regular.tint(tint), in: shape)
                .overlay(shape.strokeBorder(border, lineWidth: 0.9))
                .glassExteriorShadow(
                    in: shape,
                    color: Color.black.opacity(isDark ? 0.34 : 0.12),
                    radius: 14,
                    y: 6
                )
        } else {
            content
                .background(shape.fill(.ultraThinMaterial).overlay(shape.fill(tint)))
                .clipShape(shape)
                .overlay(shape.strokeBorder(border, lineWidth: 0.9))
                .shadow(color: Color.black.opacity(isDark ? 0.28 : 0.10), radius: 12, y: 5)
        }
    }
}
