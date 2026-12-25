import AppKit
import CoreText
import Foundation
import SwiftUI

private enum MermaidSafetyLimits {
    static let maxGraphNodes = 600
    static let maxGraphEdges = 2400
    static let maxSequenceElements = 600
    static let maxPieSlices = 64
    static let maxSubgraphDepth = 64
    /// Keep rendered SwiftUI Canvas under 7200pt so 2x Retina stays safely below Metal's 16384px texture cap.
    static let maxRenderCanvasPoints: CGFloat = 7200

    static func maxSafeZoom(for contentSize: CGSize) -> CGFloat {
        let maxDim = max(contentSize.width, contentSize.height)
        guard maxDim.isFinite, maxDim > 1 else { return 2.5 }
        return min(2.5, max(0.2, maxRenderCanvasPoints / maxDim))
    }

    static func clampedZoom(for contentSize: CGSize, requestedZoom: CGFloat) -> CGFloat {
        let safeRequested = requestedZoom.isFinite ? max(0.1, requestedZoom) : 1.0
        let maxDim = max(contentSize.width, contentSize.height)
        guard maxDim.isFinite, maxDim > 1 else { return safeRequested }
        if maxDim * safeRequested <= maxRenderCanvasPoints {
            return safeRequested
        }
        return max(0.1, maxRenderCanvasPoints / maxDim)
    }
}

// MARK: - Mermaid Diagram Models

enum MermaidFlowDirection: String, Equatable, Hashable, Sendable {
    case td
    case lr
    case rl
    case bt

    var isHorizontal: Bool { self == .lr || self == .rl }
    var isReversed: Bool { self == .rl || self == .bt }
}

enum MermaidNodeShape: String, Equatable, Hashable, Sendable {
    case rect
    case rounded
    case diamond
    case circle
    case stadium
    case database
}

enum MermaidEdgeStyle: String, Equatable, Hashable, Sendable {
    case solid
    case dashed
    case thick
}

struct MermaidFlowNode: Equatable, Hashable, Sendable {
    var id: String
    var label: String
    var shape: MermaidNodeShape
    var subgraphID: String? = nil
    var isStartTerminal: Bool = false
    var isEndTerminal: Bool = false
}

struct MermaidFlowEdge: Equatable, Hashable, Sendable {
    var from: String
    var to: String
    var label: String?
    var style: MermaidEdgeStyle
    var hasArrow: Bool
}

struct MermaidFlowSubgraph: Equatable, Hashable, Sendable {
    var id: String
    var title: String
    var parentID: String? = nil
    var nodeIDs: [String]
}

struct MermaidFlowchart: Equatable, Hashable, Sendable {
    var direction: MermaidFlowDirection
    var nodes: [MermaidFlowNode]
    var edges: [MermaidFlowEdge]
    var subgraphs: [MermaidFlowSubgraph]
}

struct MermaidSequenceParticipant: Equatable, Hashable, Sendable {
    var id: String
    var alias: String
    var isActor: Bool
}

enum MermaidNotePosition: String, Equatable, Hashable, Sendable {
    case over
    case leftOf
    case rightOf
}

enum MermaidSequenceBlockKind: String, Equatable, Hashable, Sendable {
    case alt
    case opt
    case loop
    case par
    case critical
    case breakBlock = "break"
}

struct MermaidSequenceBlockSection: Equatable, Hashable, Sendable {
    var label: String?
    var elements: [MermaidSequenceElement]
}

indirect enum MermaidSequenceElement: Equatable, Hashable, Sendable {
    case message(from: String, to: String, text: String, isDashed: Bool, hasArrow: Bool)
    case note(position: MermaidNotePosition, participants: [String], text: String)
    case block(kind: MermaidSequenceBlockKind, label: String, sections: [MermaidSequenceBlockSection])
}

struct MermaidSequenceDiagram: Equatable, Hashable, Sendable {
    var title: String?
    var autonumber: Bool
    var participants: [MermaidSequenceParticipant]
    var elements: [MermaidSequenceElement]
}

struct MermaidStateDiagram: Equatable, Hashable, Sendable {
    var title: String?
    var flowchart: MermaidFlowchart
}

struct MermaidClassNode: Equatable, Hashable, Sendable {
    var id: String
    var displayName: String
    var stereotype: String?
    var members: [String]
}

enum MermaidClassRelationKind: String, Equatable, Hashable, Sendable {
    case inheritance
    case composition
    case aggregation
    case association
    case dependency
    case realization
    case link
}

struct MermaidClassRelation: Equatable, Hashable, Sendable {
    var from: String
    var to: String
    var kind: MermaidClassRelationKind
    var label: String?
}

struct MermaidClassDiagram: Equatable, Hashable, Sendable {
    var classes: [MermaidClassNode]
    var relations: [MermaidClassRelation]
}

struct MermaidERAttribute: Equatable, Hashable, Sendable {
    var type: String
    var name: String
    var key: String?
}

struct MermaidEREntity: Equatable, Hashable, Sendable {
    var name: String
    var attributes: [MermaidERAttribute]
}

struct MermaidERRelation: Equatable, Hashable, Sendable {
    var from: String
    var to: String
    var cardinality: String
    var label: String
}

struct MermaidERDiagram: Equatable, Hashable, Sendable {
    var entities: [MermaidEREntity]
    var relations: [MermaidERRelation]
}

struct MermaidPieSlice: Equatable, Hashable, Sendable {
    var label: String
    var value: Double
}

struct MermaidPieChart: Equatable, Hashable, Sendable {
    var title: String?
    var showData: Bool
    var slices: [MermaidPieSlice]
}

enum MermaidDiagram: Equatable, Hashable, Sendable {
    case flowchart(MermaidFlowchart)
    case sequence(MermaidSequenceDiagram)
    case state(MermaidStateDiagram)
    case classDiagram(MermaidClassDiagram)
    case erDiagram(MermaidERDiagram)
    case pie(MermaidPieChart)

    var kindBadge: String {
        switch self {
        case .flowchart: return "flowchart"
        case .sequence: return "sequence"
        case .state: return "state"
        case .classDiagram: return "class"
        case .erDiagram: return "er"
        case .pie: return "pie"
        }
    }
}

enum MermaidParseStatus: Equatable, Sendable {
    case parsed(MermaidDiagram)
    case incomplete
    case unsupported(String?)
}

// MARK: - Parse & Layout Cache

struct MermaidTextStyle: Equatable, Hashable, Sendable {
    var fontFamily: String? = nil
    var fontSize: CGFloat? = nil
    var fontWeight: CodeFontWeight? = nil
    var isBold: Bool = false
    var isItalic: Bool = false

    static let `default` = MermaidTextStyle()

    func merged(fontFamily fallbackFamily: String?) -> MermaidTextStyle {
        var copy = self
        if copy.fontFamily == nil {
            copy.fontFamily = fallbackFamily
        }
        return copy
    }

    func scaledPointSize(_ baseSize: CGFloat) -> CGFloat {
        guard let fontSize else { return baseSize }
        return max(8, baseSize * (fontSize / 12.0))
    }

    func resolvedWeight(requested: Font.Weight) -> CodeFontWeight {
        let baseWeight: CodeFontWeight = fontWeight ?? CodeFontWeight.from(requested)
        guard isBold else { return baseWeight }
        if baseWeight.rank >= CodeFontWeight.bold.rank {
            let boosted = min(CodeFontWeight.allCases.count - 1, baseWeight.rank + 2)
            return CodeFontWeight.allCases[boosted]
        }
        return .bold
    }
}

private enum MermaidTypography {
    /// Pure CoreText font resolution — 100% thread-safe and aligned with `SystemFonts.resolveNSFont` / SwiftUI `Font`.
    static func ctFont(
        size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        family: String?,
        textStyle: MermaidTextStyle = .default
    ) -> CTFont {
        let effective = textStyle.merged(fontFamily: family)
        let resolvedFamily = (design == .default) ? effective.fontFamily : nil
        let pointSize = max(6, effective.scaledPointSize(size))
        let resolvedWeight = effective.resolvedWeight(requested: weight)
        return SystemFonts.resolveCTFont(
            family: resolvedFamily,
            size: pointSize,
            weight: resolvedWeight,
            italic: effective.isItalic,
            design: design
        )
    }

    /// Thread-safe CoreText single-line typographic width measurement.
    static func measureLineWidth(_ text: String, font: CTFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let attrs = [kCTFontAttributeName: font] as CFDictionary
        guard let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs) else {
            return 0
        }
        let line = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return width.isFinite ? max(0, width) : 0
    }

    static func lineHeight(for font: CTFont, extra: CGFloat = 2) -> CGFloat {
        ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font) + extra)
    }

    static func font(
        size: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        family: String?,
        textStyle: MermaidTextStyle = .default
    ) -> Font {
        let effective = textStyle.merged(fontFamily: family)
        let resolvedFamily = (design == .default) ? effective.fontFamily : nil
        return SystemFonts.swiftUIFont(
            family: resolvedFamily,
            size: effective.scaledPointSize(size),
            weight: effective.resolvedWeight(requested: weight),
            italic: effective.isItalic,
            design: design
        )
    }
}

private final class MermaidRenderCache: @unchecked Sendable {
    static let shared = MermaidRenderCache()

    private struct GraphKey: Hashable, Sendable {
        let diagram: MermaidDiagram
        let textStyle: MermaidTextStyle
        let widthBucket: Int
    }

    private struct SequenceKey: Hashable, Sendable {
        let diagram: MermaidSequenceDiagram
        let textStyle: MermaidTextStyle
    }

    private struct PieKey: Hashable, Sendable {
        let chart: MermaidPieChart
        let zoomCentis: Int
        let textStyle: MermaidTextStyle
    }

    private let parseCache = BoundedLRUCache<String, MermaidParseStatus>(
        maxEntries: 256,
        maxBytes: 4 * 1024 * 1024
    )
    private let graphCache = BoundedLRUCache<GraphKey, GraphLayoutResult>(
        maxEntries: 192,
        maxBytes: 8 * 1024 * 1024
    )
    private let sequenceCache = BoundedLRUCache<SequenceKey, MermaidSequenceLayoutData>(
        maxEntries: 128,
        maxBytes: 4 * 1024 * 1024
    )
    private let pieCache = BoundedLRUCache<PieKey, CGSize>(
        maxEntries: 128,
        maxBytes: 512 * 1024
    )

    func inspect(_ source: String, compute: () -> MermaidParseStatus) -> MermaidParseStatus {
        if let hit = parseCache.get(source) {
            return hit
        }
        let parsed = compute()
        let cost = max(256, source.utf8.count * 3)
        parseCache.set(parsed, for: source, cost: cost)
        return parsed
    }

    func graphLayout(
        for diagram: MermaidDiagram,
        textStyle: MermaidTextStyle = .default,
        widthBucket: Int = 0,
        compute: () -> GraphLayoutResult
    ) -> GraphLayoutResult {
        let key = GraphKey(diagram: diagram, textStyle: textStyle, widthBucket: widthBucket)
        if let hit = graphCache.get(key) {
            return hit
        }
        let computed = compute()
        let cost = max(1024, computed.nodes.count * 320 + computed.routedEdges.count * 256 + computed.subgraphs.count * 128)
        graphCache.set(computed, for: key, cost: cost)
        return computed
    }

    func sequenceLayout(for diagram: MermaidSequenceDiagram, textStyle: MermaidTextStyle = .default, compute: () -> MermaidSequenceLayoutData) -> MermaidSequenceLayoutData {
        let key = SequenceKey(diagram: diagram, textStyle: textStyle)
        if let hit = sequenceCache.get(key) {
            return hit
        }
        let computed = compute()
        let cost = max(1024, computed.rows.count * 192 + computed.blocks.count * 160 + computed.columnXs.count * 64)
        sequenceCache.set(computed, for: key, cost: cost)
        return computed
    }

    func piePreferredSize(
        for chart: MermaidPieChart,
        zoomScale: CGFloat,
        textStyle: MermaidTextStyle,
        compute: () -> CGSize
    ) -> CGSize {
        let key = PieKey(
            chart: chart,
            zoomCentis: Int((zoomScale * 100).rounded()),
            textStyle: textStyle
        )
        if let hit = pieCache.get(key) {
            return hit
        }
        let computed = compute()
        pieCache.set(computed, for: key, cost: max(128, chart.slices.count * 64 + 128))
        return computed
    }
}

// MARK: - Pure-Swift Mermaid Parser

enum MermaidDiagramParser {
    /// Strips the incomplete trailing line (after the last `\n`) when a Mermaid fence is still open during streaming.
    static func streamingInspectSource(for source: String, isOpenFence: Bool) -> String {
        guard isOpenFence else { return source }
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard let lastNewline = normalized.lastIndex(of: "\n") else {
            return ""
        }
        return String(normalized[..<lastNewline])
    }

    /// Parses Mermaid source into a structured diagram model, returning `nil` if empty, incomplete, or unsupported.
    static func parse(_ source: String) -> MermaidDiagram? {
        if case let .parsed(diagram) = inspect(source) {
            return diagram
        }
        return nil
    }

    /// Inspects Mermaid source to distinguish a parsed diagram from an incomplete streaming fence or unsupported type.
    static func inspect(_ source: String) -> MermaidParseStatus {
        MermaidRenderCache.shared.inspect(source) {
            computeInspect(source)
        }
    }

    /// Pre-parses and pre-computes layout for a Mermaid block off the main thread.
    static func prewarm(
        source: String,
        availableWidth: CGFloat? = nil,
        textStyle: MermaidTextStyle = .default
    ) {
        guard case let .parsed(diagram) = inspect(source) else { return }
        let responsive = MermaidDiagramView.responsiveDiagram(
            for: diagram,
            availableWidth: availableWidth,
            textStyle: textStyle
        )
        _ = MermaidDiagramView.preferredContentSize(
            for: responsive,
            zoomScale: 1.0,
            textStyle: textStyle,
            availableWidth: availableWidth
        )
    }

    private static func computeInspect(_ source: String) -> MermaidParseStatus {
        let cleanedLines = preprocessLines(source)
        guard !cleanedLines.isEmpty else {
            return .incomplete
        }

        // Streaming safety: if there is an unclosed double quote in any non-comment line, wait for completion.
        if hasUnclosedDoubleQuote(in: cleanedLines) {
            return .incomplete
        }

        let headerRaw = cleanedLines[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let headerTokens = splitWhitespaceOutsideQuotes(headerRaw)
        guard let keyword = headerTokens.first?.lowercased() else {
            return .incomplete
        }

        let bodyLines = Array(cleanedLines.dropFirst())

        switch keyword {
        case "flowchart", "graph":
            if let dirToken = headerTokens.dropFirst().first?.lowercased(),
               parseDirection(dirToken) == nil,
               headerTokens.count == 2 {
                // e.g. partial header token while streaming
                if ["t", "l", "r", "b"].contains(dirToken) {
                    return .incomplete
                }
            }
            guard let flowchart = parseFlowchart(headerTokens: headerTokens, lines: bodyLines) else {
                return .incomplete
            }
            return .parsed(.flowchart(flowchart))

        case "sequencediagram":
            guard let seq = parseSequenceDiagram(lines: bodyLines) else {
                return .incomplete
            }
            return .parsed(.sequence(seq))

        case "statediagram", "statediagram-v2":
            guard let state = parseStateDiagram(lines: bodyLines) else {
                return .incomplete
            }
            return .parsed(.state(state))

        case "classdiagram":
            guard let cls = parseClassDiagram(lines: bodyLines) else {
                return .incomplete
            }
            return .parsed(.classDiagram(cls))

        case "erdiagram":
            guard let er = parseERDiagram(lines: bodyLines) else {
                return .incomplete
            }
            return .parsed(.erDiagram(er))

        case "pie":
            guard let pie = parsePieChart(headerLine: headerRaw, lines: bodyLines) else {
                return .incomplete
            }
            return .parsed(.pie(pie))

        default:
            // Detect partial prefix of a supported header during early streaming tokens.
            let supportedHeaders = ["flowchart", "graph", "sequencediagram", "statediagram", "statediagram-v2", "classdiagram", "erdiagram", "pie"]
            if bodyLines.isEmpty && supportedHeaders.contains(where: { $0.hasPrefix(keyword) }) {
                return .incomplete
            }
            return .unsupported(headerTokens.first)
        }
    }

    // MARK: - Preprocessing

    private static func preprocessLines(_ source: String) -> [String] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var result: [String] = []
        var inInitDirective = false

        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine)

            if inInitDirective {
                if let endRange = line.range(of: "}%%") {
                    line = String(line[endRange.upperBound...])
                    inInitDirective = false
                } else {
                    continue
                }
            }

            if let initStart = line.range(of: "%%{") {
                if let initEnd = line[initStart.upperBound...].range(of: "}%%") {
                    line.removeSubrange(initStart.lowerBound..<initEnd.upperBound)
                } else {
                    line = String(line[..<initStart.lowerBound])
                    inInitDirective = true
                }
            }

            line = stripLineCommentOutsideQuotes(line)
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            for stmt in splitStatementsOutsideQuotesAndBrackets(trimmed) {
                let s = stmt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty {
                    result.append(s)
                }
            }
        }
        return result
    }

    private static func stripLineCommentOutsideQuotes(_ line: String) -> String {
        var inQuotes = false
        var escaped = false
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && inQuotes {
                escaped = true
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if !inQuotes && ch == "%" {
                let next = line.index(after: idx)
                if next < line.endIndex && line[next] == "%" {
                    return String(line[..<idx])
                }
            }
            idx = line.index(after: idx)
        }
        return line
    }

    private static func hasUnclosedDoubleQuote(in lines: [String]) -> Bool {
        for line in lines {
            var inQuotes = false
            var escaped = false
            for ch in line {
                if escaped {
                    escaped = false
                } else if ch == "\\" && inQuotes {
                    escaped = true
                } else if ch == "\"" {
                    inQuotes.toggle()
                }
            }
            if inQuotes { return true }
        }
        return false
    }

    private static func splitStatementsOutsideQuotesAndBrackets(_ line: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        var bracketDepth = 0

        for ch in line {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if !inQuotes {
                if ch == "[" || ch == "(" || ch == "{" {
                    bracketDepth += 1
                } else if (ch == "]" || ch == ")" || ch == "}") && bracketDepth > 0 {
                    bracketDepth -= 1
                } else if ch == ";" && bracketDepth == 0 {
                    parts.append(current)
                    current.removeAll(keepingCapacity: true)
                    continue
                }
            }
            current.append(ch)
        }
        if !current.isEmpty {
            parts.append(current)
        }
        return parts
    }

    private static func splitWhitespaceOutsideQuotes(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for ch in text {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if !inQuotes && ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func normalizeLabel(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2 && s.hasPrefix("\"") && s.hasSuffix("\"") {
            s = String(s.dropFirst().dropLast())
        } else if s.count >= 2 && s.hasPrefix("'") && s.hasSuffix("'") {
            s = String(s.dropFirst().dropLast())
        } else if s.count >= 2 && s.hasPrefix("`") && s.hasSuffix("`") {
            s = String(s.dropFirst().dropLast())
        }
        s = s
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "<br />", with: "\n")
            .replacingOccurrences(of: "<br>", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseDirection(_ token: String?) -> MermaidFlowDirection? {
        guard let lower = token?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return nil
        }
        switch lower {
        case "td", "tb": return .td
        case "lr": return .lr
        case "rl": return .rl
        case "bt": return .bt
        default: return nil
        }
    }

    // MARK: - Flowchart Parser

    private struct MutableSubgraph {
        let id: String
        let title: String
        let parentID: String?
        var nodeIDs: [String] = []
    }

    private static func parseFlowchart(headerTokens: [String], lines: [String]) -> MermaidFlowchart? {
        let direction = parseDirection(headerTokens.dropFirst().first) ?? .td
        var nodeMap: [String: MermaidFlowNode] = [:]
        var nodeOrder: [String] = []
        var edges: [MermaidFlowEdge] = []
        var subgraphs: [MutableSubgraph] = []
        var subgraphStack: [Int] = [] // indices into `subgraphs`
        var usedSubgraphIDs: Set<String> = []
        var subgraphCounter = 0

        func uniqueSubgraphID(from base: String, counter: Int) -> String {
            if usedSubgraphIDs.insert(base).inserted {
                return base
            }
            var suffix = counter
            var candidate = "\(base)__\(suffix)"
            while !usedSubgraphIDs.insert(candidate).inserted {
                suffix += 1
                candidate = "\(base)__\(suffix)"
            }
            return candidate
        }

        func registerNode(_ parsed: MermaidFlowNode) -> Bool {
            let currentSubgraphID = subgraphStack.last.map { subgraphs[$0].id }
            let stackIDs = subgraphStack.map { subgraphs[$0].id }
            let ownerID: String?
            if var existing = nodeMap[parsed.id] {
                // Upgrade bare placeholder label/shape when explicit definition appears.
                if existing.label == existing.id && parsed.label != parsed.id {
                    existing.label = parsed.label
                } else if parsed.label != parsed.id {
                    existing.label = parsed.label
                }
                if existing.shape == .rect && parsed.shape != .rect {
                    existing.shape = parsed.shape
                } else if parsed.label != parsed.id {
                    existing.shape = parsed.shape
                }
                if existing.subgraphID == nil, let sgID = currentSubgraphID {
                    existing.subgraphID = sgID
                } else if let prevID = existing.subgraphID,
                          let curID = currentSubgraphID,
                          prevID != curID,
                          stackIDs.contains(prevID) {
                    existing.subgraphID = curID
                }
                ownerID = existing.subgraphID
                nodeMap[parsed.id] = existing
            } else {
                guard nodeOrder.count < MermaidSafetyLimits.maxGraphNodes else { return false }
                var inserted = parsed
                if inserted.subgraphID == nil {
                    inserted.subgraphID = currentSubgraphID
                }
                ownerID = inserted.subgraphID
                nodeMap[parsed.id] = inserted
                nodeOrder.append(parsed.id)
            }

            // Record node membership only along its owning subgraph ancestor chain,
            // so referencing a node from another sibling subgraph doesn't pull it into both boxes.
            if let ownerID, stackIDs.contains(ownerID) {
                for sgIdx in subgraphStack {
                    if !subgraphs[sgIdx].nodeIDs.contains(parsed.id) {
                        subgraphs[sgIdx].nodeIDs.append(parsed.id)
                    }
                    if subgraphs[sgIdx].id == ownerID { break }
                }
            }
            return true
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let lower = trimmed.lowercased()
            if lower == "end" {
                if !subgraphStack.isEmpty {
                    subgraphStack.removeLast()
                }
                continue
            }
            if lower.hasPrefix("subgraph ") || lower == "subgraph" {
                let rest = String(trimmed.dropFirst(min(trimmed.count, 8))).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rest.isEmpty else { return nil }
                guard subgraphStack.count < MermaidSafetyLimits.maxSubgraphDepth else { return nil }
                subgraphCounter += 1
                let (rawID, sgTitle) = parseSubgraphHeader(rest, fallbackIndex: subgraphCounter)
                let sgID = uniqueSubgraphID(from: rawID, counter: subgraphCounter)
                let parentID = subgraphStack.last.map { subgraphs[$0].id }
                let idx = subgraphs.count
                subgraphs.append(MutableSubgraph(id: sgID, title: sgTitle, parentID: parentID))
                subgraphStack.append(idx)
                continue
            }
            if lower.hasPrefix("direction ") {
                continue
            }
            if lower.hasPrefix("classdef ") || lower.hasPrefix("class ") || lower.hasPrefix("style ")
                || lower.hasPrefix("linkstyle ") || lower.hasPrefix("click ") || lower.hasPrefix("acc") {
                continue
            }

            if let chain = parseFlowStatement(trimmed) {
                for group in chain.groups {
                    for node in group {
                        guard registerNode(node) else { return nil }
                    }
                }
                for (index, op) in chain.operators.enumerated() {
                    let leftNodes = chain.groups[index]
                    let rightNodes = chain.groups[index + 1]
                    for fromNode in leftNodes {
                        for toNode in rightNodes {
                            guard edges.count < MermaidSafetyLimits.maxGraphEdges else { return nil }
                            edges.append(MermaidFlowEdge(
                                from: fromNode.id,
                                to: toNode.id,
                                label: op.label,
                                style: op.style,
                                hasArrow: op.hasArrow
                            ))
                        }
                    }
                }
            } else {
                // Check for unbalanced brackets on partial streaming line
                if hasUnbalancedNodeDelimiters(trimmed) {
                    return nil
                }
            }
        }

        // If a subgraph block isn't closed yet while streaming, wait for `end`.
        guard subgraphStack.isEmpty else { return nil }
        guard !nodeOrder.isEmpty else { return nil }

        let nodes = nodeOrder.compactMap { nodeMap[$0] }
        let finalSubgraphs = subgraphs.map {
            MermaidFlowSubgraph(id: $0.id, title: $0.title, parentID: $0.parentID, nodeIDs: $0.nodeIDs)
        }
        return MermaidFlowchart(direction: direction, nodes: nodes, edges: edges, subgraphs: finalSubgraphs)
    }

    private static func parseSubgraphHeader(_ raw: String, fallbackIndex: Int) -> (id: String, title: String) {
        // Forms: `id [Title]`, `id["Title"]`, `"Title"`, `Title`
        if raw.hasPrefix("\"") {
            let title = normalizeLabel(raw)
            return ("sg_\(fallbackIndex)", title.isEmpty ? "Group \(fallbackIndex)" : title)
        }
        if let openBracket = raw.firstIndex(of: "["),
           let closeBracket = raw.lastIndex(of: "]"),
           openBracket < closeBracket {
            let id = String(raw[..<openBracket]).trimmingCharacters(in: .whitespacesAndNewlines)
            let inner = String(raw[raw.index(after: openBracket)..<closeBracket])
            let title = normalizeLabel(inner)
            let resolvedID = id.isEmpty ? "sg_\(fallbackIndex)" : id
            return (resolvedID, title.isEmpty ? resolvedID : title)
        }
        let clean = normalizeLabel(raw)
        let id = clean.replacingOccurrences(of: " ", with: "_")
        return (id.isEmpty ? "sg_\(fallbackIndex)" : id, clean.isEmpty ? "Group \(fallbackIndex)" : clean)
    }

    private static func hasUnbalancedNodeDelimiters(_ line: String) -> Bool {
        var square = 0
        var paren = 0
        var curly = 0
        var inQuotes = false
        var escaped = false
        for ch in line {
            if escaped { escaped = false; continue }
            if ch == "\\" && inQuotes { escaped = true; continue }
            if ch == "\"" { inQuotes.toggle(); continue }
            if inQuotes { continue }
            switch ch {
            case "[": square += 1
            case "]": square -= 1
            case "(": paren += 1
            case ")": paren -= 1
            case "{": curly += 1
            case "}": curly -= 1
            default: break
            }
        }
        return square > 0 || paren > 0 || curly > 0
    }

    private struct ParsedEdgeOp {
        var style: MermaidEdgeStyle
        var hasArrow: Bool
        var label: String?
    }

    private struct ParsedFlowChain {
        var groups: [[MermaidFlowNode]]
        var operators: [ParsedEdgeOp]
    }

    private static func parseFlowStatement(_ line: String) -> ParsedFlowChain? {
        var cursor = line.startIndex
        var groups: [[MermaidFlowNode]] = []
        var operators: [ParsedEdgeOp] = []

        func skipSpaces() {
            while cursor < line.endIndex && line[cursor].isWhitespace {
                cursor = line.index(after: cursor)
            }
        }

        skipSpaces()
        guard let firstGroup = consumeNodeGroup(line, cursor: &cursor) else {
            return nil
        }
        groups.append(firstGroup)

        while true {
            skipSpaces()
            if cursor >= line.endIndex { break }
            guard let op = consumeEdgeOperator(line, cursor: &cursor) else {
                // Trailing unparsed tokens -> fail this statement cleanly if there's junk
                return nil
            }
            skipSpaces()
            guard let nextGroup = consumeNodeGroup(line, cursor: &cursor) else {
                return nil
            }
            operators.append(op)
            groups.append(nextGroup)
        }

        return ParsedFlowChain(groups: groups, operators: operators)
    }

    private static func consumeNodeGroup(_ line: String, cursor: inout String.Index) -> [MermaidFlowNode]? {
        var nodes: [MermaidFlowNode] = []
        guard let first = consumeSingleNode(line, cursor: &cursor) else { return nil }
        nodes.append(first)

        while true {
            var probe = cursor
            while probe < line.endIndex && line[probe].isWhitespace {
                probe = line.index(after: probe)
            }
            guard probe < line.endIndex && line[probe] == "&" else { break }
            probe = line.index(after: probe)
            while probe < line.endIndex && line[probe].isWhitespace {
                probe = line.index(after: probe)
            }
            guard let next = consumeSingleNode(line, cursor: &probe) else { break }
            cursor = probe
            nodes.append(next)
        }

        return nodes
    }

    private static func consumeSingleNode(_ line: String, cursor: inout String.Index) -> MermaidFlowNode? {
        let start = cursor
        // Read node ID up to whitespace or shape/edge delimiter
        while cursor < line.endIndex {
            let ch = line[cursor]
            if ch.isWhitespace || ch == "[" || ch == "(" || ch == "{" || ch == "&" || ch == ":" {
                break
            }
            // Stop before edge starts (`--`, `-.`, `==`, `<--`, `o--`, `x--`)
            if ch == "-" || ch == "=" || ch == "<" {
                let remaining = line[cursor...]
                if remaining.hasPrefix("--") || remaining.hasPrefix("-.") || remaining.hasPrefix("==")
                    || remaining.hasPrefix("<--") || remaining.hasPrefix("<-.") || remaining.hasPrefix("<==") {
                    break
                }
            }
            cursor = line.index(after: cursor)
        }

        let rawID = String(line[start..<cursor]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawID.isEmpty else { return nil }

        // Optional shape immediately following node ID (or after spaces? Standard Mermaid allows no spaces or spaces before shape; keep tight)
        var shape: MermaidNodeShape = .rect
        var label = rawID

        if cursor < line.endIndex {
            let remaining = line[cursor...]
            if remaining.hasPrefix("(("), let extracted = consumeBalanced(line, cursor: &cursor, open: "((", close: "))") {
                shape = .circle
                label = normalizeLabel(extracted)
            } else if remaining.hasPrefix("(["), let extracted = consumeBalanced(line, cursor: &cursor, open: "([", close: "])") {
                shape = .stadium
                label = normalizeLabel(extracted)
            } else if remaining.hasPrefix("[("), let extracted = consumeBalanced(line, cursor: &cursor, open: "[(", close: ")]") {
                shape = .database
                label = normalizeLabel(extracted)
            } else if remaining.hasPrefix("[["), let extracted = consumeBalanced(line, cursor: &cursor, open: "[[", close: "]]") {
                shape = .rect
                label = normalizeLabel(extracted)
            } else if remaining.hasPrefix("{{"), let extracted = consumeBalanced(line, cursor: &cursor, open: "{{", close: "}}") {
                shape = .diamond
                label = normalizeLabel(extracted)
            } else if remaining.hasPrefix("["), let extracted = consumeBalanced(line, cursor: &cursor, open: "[", close: "]") {
                shape = .rect
                label = normalizeLabel(extracted)
            } else if remaining.hasPrefix("("), let extracted = consumeBalanced(line, cursor: &cursor, open: "(", close: ")") {
                shape = .rounded
                label = normalizeLabel(extracted)
            } else if remaining.hasPrefix("{"), let extracted = consumeBalanced(line, cursor: &cursor, open: "{", close: "}") {
                shape = .diamond
                label = normalizeLabel(extracted)
            }
        }

        // Skip optional `:::className`
        if cursor < line.endIndex && line[cursor...].hasPrefix(":::") {
            cursor = line.index(cursor, offsetBy: 3)
            while cursor < line.endIndex && !line[cursor].isWhitespace && line[cursor] != "&" {
                cursor = line.index(after: cursor)
            }
        }

        if label.isEmpty { label = rawID }
        return MermaidFlowNode(id: rawID, label: label, shape: shape)
    }

    private static func consumeBalanced(
        _ line: String,
        cursor: inout String.Index,
        open: String,
        close: String
    ) -> String? {
        guard line[cursor...].hasPrefix(open) else { return nil }
        let contentStart = line.index(cursor, offsetBy: open.count)
        var idx = contentStart
        var inQuotes = false
        var escaped = false
        var depth = 1
        var innerParen = 0
        var innerBracket = 0
        var innerBrace = 0
        let symmetricDelimiter = (open == close)
        let trackParen = !symmetricDelimiter && close.contains(")")
        let trackBracket = !symmetricDelimiter && close.contains("]")
        let trackBrace = !symmetricDelimiter && close.contains("}")

        while idx < line.endIndex {
            let ch = line[idx]
            if escaped {
                escaped = false
                idx = line.index(after: idx)
                continue
            }
            if ch == "\\" && inQuotes {
                escaped = true
                idx = line.index(after: idx)
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                idx = line.index(after: idx)
                continue
            }
            if !inQuotes {
                if symmetricDelimiter {
                    if line[idx...].hasPrefix(close) {
                        let extracted = String(line[contentStart..<idx])
                        cursor = line.index(idx, offsetBy: close.count)
                        return extracted
                    }
                } else if close.count == 2 {
                    let canCloseOuter = (!trackParen || innerParen == 0)
                        && (!trackBracket || innerBracket == 0)
                        && (!trackBrace || innerBrace == 0)
                    if canCloseOuter && line[idx...].hasPrefix(close) {
                        depth -= 1
                        if depth == 0 {
                            let extracted = String(line[contentStart..<idx])
                            cursor = line.index(idx, offsetBy: close.count)
                            return extracted
                        }
                        idx = line.index(idx, offsetBy: close.count)
                        continue
                    } else if open.count == 2 && line[idx...].hasPrefix(open) {
                        depth += 1
                        idx = line.index(idx, offsetBy: open.count)
                        continue
                    } else if trackParen && ch == "(" {
                        innerParen += 1
                    } else if trackParen && ch == ")" && innerParen > 0 {
                        innerParen -= 1
                    } else if trackBracket && ch == "[" {
                        innerBracket += 1
                    } else if trackBracket && ch == "]" && innerBracket > 0 {
                        innerBracket -= 1
                    } else if trackBrace && ch == "{" {
                        innerBrace += 1
                    } else if trackBrace && ch == "}" && innerBrace > 0 {
                        innerBrace -= 1
                    }
                } else {
                    if ch == close.first {
                        depth -= 1
                        if depth == 0 {
                            let extracted = String(line[contentStart..<idx])
                            cursor = line.index(after: idx)
                            return extracted
                        }
                    } else if ch == open.first {
                        depth += 1
                    }
                }
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func consumeEdgeOperator(_ line: String, cursor: inout String.Index) -> ParsedEdgeOp? {
        let rest = line[cursor...]

        // 1. Pre-arrow labeled forms:
        //    `-- "label" -->`, `-- label -->`, `-- label ---`, `-. label .->`, `== label ==>`
        if rest.hasPrefix("-- ") || rest.hasPrefix("-\"") {
            let afterPrefix = line.index(cursor, offsetBy: 2)
            if let (label, endIdx) = matchLabeledSuffix(in: line, from: afterPrefix, endTokens: ["-->", "---"]) {
                let tokenUsed = line[endIdx...].hasPrefix("-->") ? "-->" : "---"
                cursor = line.index(endIdx, offsetBy: tokenUsed.count)
                return ParsedEdgeOp(style: .solid, hasArrow: tokenUsed == "-->", label: label)
            }
        }
        if rest.hasPrefix("-. ") || rest.hasPrefix("-.\"") {
            let afterPrefix = line.index(cursor, offsetBy: 2)
            if let (label, endIdx) = matchLabeledSuffix(in: line, from: afterPrefix, endTokens: [".->", ".-"]) {
                let tokenUsed = line[endIdx...].hasPrefix(".->") ? ".->" : ".-"
                cursor = line.index(endIdx, offsetBy: tokenUsed.count)
                return ParsedEdgeOp(style: .dashed, hasArrow: tokenUsed == ".->", label: label)
            }
        }
        if rest.hasPrefix("== ") || rest.hasPrefix("==\"") {
            let afterPrefix = line.index(cursor, offsetBy: 2)
            if let (label, endIdx) = matchLabeledSuffix(in: line, from: afterPrefix, endTokens: ["==>", "==="]) {
                let tokenUsed = line[endIdx...].hasPrefix("==>") ? "==>" : "==="
                cursor = line.index(endIdx, offsetBy: tokenUsed.count)
                return ParsedEdgeOp(style: .thick, hasArrow: tokenUsed == "==>", label: label)
            }
        }

        // 2. Direct arrow operators (longest first)
        let directOps: [(prefix: String, style: MermaidEdgeStyle, arrow: Bool)] = [
            ("<-->", .solid, true),
            ("-.->", .dashed, true),
            ("===>", .thick, true),
            ("--->", .solid, true),
            ("-->", .solid, true),
            ("==>", .thick, true),
            ("-.-", .dashed, false),
            ("===", .thick, false),
            ("---", .solid, false),
            ("--o", .solid, true),
            ("--x", .solid, true),
        ]

        var matched: (style: MermaidEdgeStyle, arrow: Bool)?
        for candidate in directOps {
            if rest.hasPrefix(candidate.prefix) {
                cursor = line.index(cursor, offsetBy: candidate.prefix.count)
                matched = (candidate.style, candidate.arrow)
                break
            }
        }
        guard let op = matched else { return nil }

        // Optional `|label|` immediately after arrow
        var probe = cursor
        while probe < line.endIndex && line[probe].isWhitespace {
            probe = line.index(after: probe)
        }
        var label: String? = nil
        if probe < line.endIndex && line[probe] == "|" {
            if let extracted = consumeBalanced(line, cursor: &probe, open: "|", close: "|") {
                let cleaned = normalizeLabel(extracted)
                if !cleaned.isEmpty { label = cleaned }
                cursor = probe
            }
        }

        return ParsedEdgeOp(style: op.style, hasArrow: op.arrow, label: label)
    }

    private static func matchLabeledSuffix(
        in line: String,
        from start: String.Index,
        endTokens: [String]
    ) -> (label: String?, tokenStart: String.Index)? {
        var idx = start
        var inQuotes = false
        var escaped = false
        while idx < line.endIndex {
            let ch = line[idx]
            if escaped { escaped = false; idx = line.index(after: idx); continue }
            if ch == "\\" && inQuotes { escaped = true; idx = line.index(after: idx); continue }
            if ch == "\"" { inQuotes.toggle(); idx = line.index(after: idx); continue }
            if !inQuotes {
                for tok in endTokens {
                    if line[idx...].hasPrefix(tok) {
                        let raw = String(line[start..<idx])
                        let clean = normalizeLabel(raw)
                        return (clean.isEmpty ? nil : clean, idx)
                    }
                }
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    // MARK: - Sequence Diagram Parser

    private struct MutableSequenceBlock {
        var kind: MermaidSequenceBlockKind
        var label: String
        var sections: [MermaidSequenceBlockSection]
        var activeSectionLabel: String?
        var currentElements: [MermaidSequenceElement]
    }

    private static func parseSequenceDiagram(lines: [String]) -> MermaidSequenceDiagram? {
        var title: String?
        var autonumber = false
        var participants: [MermaidSequenceParticipant] = []
        var participantIndices: [String: Int] = [:]
        var rootElements: [MermaidSequenceElement] = []
        var blockStack: [MutableSequenceBlock] = []

        func ensureParticipant(_ rawID: String, alias: String? = nil, isActor: Bool? = nil) -> String {
            let cleanID = cleanSequenceParticipantID(rawID)
            if let idx = participantIndices[cleanID] {
                if let alias { participants[idx].alias = normalizeLabel(alias) }
                if let isActor { participants[idx].isActor = isActor }
            } else {
                let resolvedAlias = alias.map(normalizeLabel) ?? cleanID
                participantIndices[cleanID] = participants.count
                participants.append(MermaidSequenceParticipant(
                    id: cleanID,
                    alias: resolvedAlias.isEmpty ? cleanID : resolvedAlias,
                    isActor: isActor ?? false
                ))
            }
            return cleanID
        }

        var totalElements = 0
        func appendElement(_ el: MermaidSequenceElement) -> Bool {
            guard totalElements < MermaidSafetyLimits.maxSequenceElements else { return false }
            totalElements += 1
            if !blockStack.isEmpty {
                blockStack[blockStack.count - 1].currentElements.append(el)
            } else {
                rootElements.append(el)
            }
            return true
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let lower = trimmed.lowercased()

            if lower == "autonumber" {
                autonumber = true
                continue
            }
            if lower.hasPrefix("title ") || lower.hasPrefix("title:") {
                let raw = trimmed.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: ": ").union(.whitespaces))
                title = normalizeLabel(raw)
                continue
            }
            if lower.hasPrefix("participant ") || lower.hasPrefix("actor ") {
                let isActor = lower.hasPrefix("actor ")
                let rest = String(trimmed.dropFirst(isActor ? 6 : 12)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let asRange = rest.range(of: " as ", options: [.caseInsensitive]) {
                    let id = String(rest[..<asRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let alias = String(rest[asRange.upperBound...])
                    _ = ensureParticipant(id, alias: alias, isActor: isActor)
                } else {
                    _ = ensureParticipant(rest, alias: rest, isActor: isActor)
                }
                continue
            }
            if lower.hasPrefix("activate ") || lower.hasPrefix("deactivate ") {
                continue
            }
            if lower.hasPrefix("box ") || lower == "end" {
                if lower == "end" {
                    guard var finished = blockStack.popLast() else { continue }
                    finished.sections.append(MermaidSequenceBlockSection(
                        label: finished.activeSectionLabel,
                        elements: finished.currentElements
                    ))
                    guard appendElement(.block(kind: finished.kind, label: finished.label, sections: finished.sections)) else { return nil }
                }
                continue
            }
            if let (blockKind, label) = parseSequenceBlockStart(trimmed) {
                guard blockStack.count < MermaidSafetyLimits.maxSubgraphDepth else { return nil }
                blockStack.append(MutableSequenceBlock(
                    kind: blockKind,
                    label: label,
                    sections: [],
                    activeSectionLabel: nil,
                    currentElements: []
                ))
                continue
            }
            if lower == "else" || lower.hasPrefix("else ") || lower == "and" || lower.hasPrefix("and ") {
                guard !blockStack.isEmpty else { continue }
                let sepLen = lower.hasPrefix("else") ? 4 : 3
                let cond = String(trimmed.dropFirst(sepLen)).trimmingCharacters(in: .whitespacesAndNewlines)
                var top = blockStack.removeLast()
                top.sections.append(MermaidSequenceBlockSection(
                    label: top.activeSectionLabel,
                    elements: top.currentElements
                ))
                top.activeSectionLabel = cond.isEmpty ? nil : cond
                top.currentElements = []
                blockStack.append(top)
                continue
            }
            if let note = parseSequenceNote(trimmed) {
                let ids = note.participants.map { ensureParticipant($0) }
                guard appendElement(.note(position: note.position, participants: ids, text: note.text)) else { return nil }
                continue
            }
            if let msg = parseSequenceMessage(trimmed) {
                let fromID = ensureParticipant(msg.from)
                let toID = ensureParticipant(msg.to)
                guard appendElement(.message(
                    from: fromID,
                    to: toID,
                    text: msg.text,
                    isDashed: msg.isDashed,
                    hasArrow: msg.hasArrow
                )) else { return nil }
                continue
            }
        }

        // Wait for closing `end` when streaming inside alt/opt/loop blocks.
        guard blockStack.isEmpty else { return nil }
        guard !participants.isEmpty && (!rootElements.isEmpty || !lines.isEmpty) else {
            return nil
        }

        return MermaidSequenceDiagram(
            title: title,
            autonumber: autonumber,
            participants: participants,
            elements: rootElements
        )
    }

    private static func cleanSequenceParticipantID(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("+") || s.hasSuffix("-") {
            s.removeLast()
        }
        return normalizeLabel(s)
    }

    private static func parseSequenceBlockStart(_ trimmed: String) -> (MermaidSequenceBlockKind, String)? {
        let lower = trimmed.lowercased()
        let mappings: [(String, MermaidSequenceBlockKind)] = [
            ("alt ", .alt),
            ("opt ", .opt),
            ("loop ", .loop),
            ("par ", .par),
            ("critical ", .critical),
            ("break ", .breakBlock),
        ]
        for (prefix, kind) in mappings {
            if lower.hasPrefix(prefix) {
                let label = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return (kind, label)
            }
        }
        if lower == "alt" || lower == "opt" || lower == "loop" || lower == "par" || lower == "critical" || lower == "break" {
            if let kind = MermaidSequenceBlockKind(rawValue: lower) {
                return (kind, "")
            }
        }
        return nil
    }

    private static func parseSequenceNote(_ trimmed: String) -> (position: MermaidNotePosition, participants: [String], text: String)? {
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("note ") else { return nil }
        guard let colonIdx = trimmed.firstIndex(of: ":") else { return nil }
        let header = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = normalizeLabel(String(trimmed[trimmed.index(after: colonIdx)...]))
        let headerLower = header.lowercased()

        let position: MermaidNotePosition
        let targetRaw: String
        if headerLower.hasPrefix("note over ") {
            position = .over
            targetRaw = String(header.dropFirst("note over ".count))
        } else if headerLower.hasPrefix("note right of ") {
            position = .rightOf
            targetRaw = String(header.dropFirst("note right of ".count))
        } else if headerLower.hasPrefix("note left of ") {
            position = .leftOf
            targetRaw = String(header.dropFirst("note left of ".count))
        } else {
            return nil
        }

        let targets = targetRaw
            .split(separator: ",")
            .map { cleanSequenceParticipantID(String($0)) }
            .filter { !$0.isEmpty }
        guard !targets.isEmpty else { return nil }
        return (position, targets, text)
    }

    private static func parseSequenceMessage(
        _ trimmed: String
    ) -> (from: String, to: String, text: String, isDashed: Bool, hasArrow: Bool)? {
        let operators: [(op: String, isDashed: Bool, hasArrow: Bool)] = [
            ("-->>", true, true),
            ("->>", false, true),
            ("--x", true, true),
            ("-x", false, true),
            ("--)", true, true),
            ("-)", false, true),
            ("-->", true, false),
            ("->", false, false),
        ]

        // Split `: message` outside quotes
        var colonIndex: String.Index? = nil
        var inQuotes = false
        for idx in trimmed.indices {
            let ch = trimmed[idx]
            if ch == "\"" { inQuotes.toggle() }
            else if !inQuotes && ch == ":" {
                colonIndex = idx
                break
            }
        }

        let lhs = colonIndex.map { String(trimmed[..<$0]) } ?? trimmed
        let msgText = colonIndex.map { normalizeLabel(String(trimmed[trimmed.index(after: $0)...])) } ?? ""

        for candidate in operators {
            if let range = lhs.range(of: candidate.op) {
                let fromRaw = String(lhs[..<range.lowerBound])
                var toRaw = String(lhs[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if toRaw.hasPrefix("+") || toRaw.hasPrefix("-") {
                    toRaw.removeFirst()
                }
                let fromID = cleanSequenceParticipantID(fromRaw)
                let toID = cleanSequenceParticipantID(toRaw)
                guard !fromID.isEmpty, !toID.isEmpty else { continue }
                return (fromID, toID, msgText, candidate.isDashed, candidate.hasArrow)
            }
        }
        return nil
    }

    // MARK: - State Diagram Parser

    private static func parseStateDiagram(lines: [String]) -> MermaidStateDiagram? {
        var direction: MermaidFlowDirection = .td
        var title: String?
        var nodeMap: [String: MermaidFlowNode] = [:]
        var nodeOrder: [String] = []
        var edges: [MermaidFlowEdge] = []
        var subgraphs: [MermaidFlowSubgraph] = []
        var compositeStack: [(id: String, title: String, nodeIDs: [String])] = []
        var usedCompositeIDs: Set<String> = []
        var compositeCounter = 0

        func uniqueCompositeID(from base: String) -> String {
            compositeCounter += 1
            if usedCompositeIDs.insert(base).inserted {
                return base
            }
            var suffix = compositeCounter
            var candidate = "\(base)__\(suffix)"
            while !usedCompositeIDs.insert(candidate).inserted {
                suffix += 1
                candidate = "\(base)__\(suffix)"
            }
            return candidate
        }

        func scopedTerminalID(isStart: Bool) -> String {
            let base = isStart ? "__start__" : "__end__"
            guard !compositeStack.isEmpty else { return base }
            let scope = compositeStack.map(\.id).joined(separator: "::")
            return "\(scope)::\(base)"
        }

        @discardableResult
        func ensureStateNode(_ id: String, label: String? = nil, isStart: Bool = false, isEnd: Bool = false) -> Bool {
            let currentCompositeID = compositeStack.last?.id
            let stackIDs = compositeStack.map(\.id)
            let ownerID: String?
            if var existing = nodeMap[id] {
                if let label, !label.isEmpty {
                    existing.label = label
                }
                if existing.subgraphID == nil, let currentCompositeID {
                    existing.subgraphID = currentCompositeID
                } else if let prevID = existing.subgraphID,
                          let currentCompositeID,
                          prevID != currentCompositeID,
                          stackIDs.contains(prevID) {
                    existing.subgraphID = currentCompositeID
                }
                ownerID = existing.subgraphID
                nodeMap[id] = existing
            } else {
                guard nodeOrder.count < MermaidSafetyLimits.maxGraphNodes else { return false }
                let shape: MermaidNodeShape = (isStart || isEnd) ? .circle : .rounded
                ownerID = currentCompositeID
                nodeMap[id] = MermaidFlowNode(
                    id: id,
                    label: label ?? id,
                    shape: shape,
                    subgraphID: currentCompositeID,
                    isStartTerminal: isStart,
                    isEndTerminal: isEnd
                )
                nodeOrder.append(id)
            }
            if let ownerID, stackIDs.contains(ownerID) {
                for idx in compositeStack.indices {
                    if !compositeStack[idx].nodeIDs.contains(id) {
                        compositeStack[idx].nodeIDs.append(id)
                    }
                    if compositeStack[idx].id == ownerID { break }
                }
            }
            return true
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let lower = trimmed.lowercased()

            if lower.hasPrefix("direction ") {
                if let dir = parseDirection(String(trimmed.dropFirst(10))) {
                    direction = dir
                }
                continue
            }
            if lower.hasPrefix("title ") {
                title = normalizeLabel(String(trimmed.dropFirst(6)))
                continue
            }
            if lower.hasPrefix("hide ") || lower.hasPrefix("note ") || lower.hasPrefix("classdef ") || lower.hasPrefix("class ") {
                continue
            }
            if trimmed == "}" {
                if let popped = compositeStack.popLast() {
                    subgraphs.append(MermaidFlowSubgraph(
                        id: popped.id,
                        title: popped.title,
                        parentID: compositeStack.last?.id,
                        nodeIDs: popped.nodeIDs
                    ))
                }
                continue
            }
            if lower.hasPrefix("state ") {
                let rest = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if rest.hasSuffix("{") {
                    guard compositeStack.count < MermaidSafetyLimits.maxSubgraphDepth else { return nil }
                    let head = String(rest.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                    let (rawID, label) = parseStateAlias(head)
                    let uniqueID = uniqueCompositeID(from: rawID)
                    compositeStack.append((id: uniqueID, title: label, nodeIDs: []))
                    continue
                }
                if let asRange = rest.range(of: " as ", options: [.caseInsensitive]) {
                    let display = normalizeLabel(String(rest[..<asRange.lowerBound]))
                    let id = String(rest[asRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !id.isEmpty {
                        guard ensureStateNode(id, label: display) else { return nil }
                    }
                    continue
                }
            }

            if let arrowRange = trimmed.range(of: "-->") {
                let leftRaw = String(trimmed[..<arrowRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rightAndLabel = String(trimmed[arrowRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rightRaw: String
                let edgeLabel: String?
                if let colonIdx = rightAndLabel.firstIndex(of: ":") {
                    rightRaw = String(rightAndLabel[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let lbl = normalizeLabel(String(rightAndLabel[rightAndLabel.index(after: colonIdx)...]))
                    edgeLabel = lbl.isEmpty ? nil : lbl
                } else {
                    rightRaw = rightAndLabel
                    edgeLabel = nil
                }

                guard !leftRaw.isEmpty, !rightRaw.isEmpty else { continue }
                let fromID = leftRaw == "[*]" ? scopedTerminalID(isStart: true) : leftRaw
                let toID = rightRaw == "[*]" ? scopedTerminalID(isStart: false) : rightRaw
                guard ensureStateNode(fromID, label: leftRaw == "[*]" ? "" : nil, isStart: leftRaw == "[*]"),
                      ensureStateNode(toID, label: rightRaw == "[*]" ? "" : nil, isEnd: rightRaw == "[*]"),
                      edges.count < MermaidSafetyLimits.maxGraphEdges else { return nil }
                edges.append(MermaidFlowEdge(from: fromID, to: toID, label: edgeLabel, style: .solid, hasArrow: true))
                continue
            }

            // `StateID : description`
            if let colonIdx = trimmed.firstIndex(of: ":") {
                let stateID = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = normalizeLabel(String(trimmed[trimmed.index(after: colonIdx)...]))
                if !stateID.isEmpty, stateID != "[*]", !desc.isEmpty {
                    let combined = nodeMap[stateID].map { existing in
                        existing.label == stateID ? "\(stateID)\n\(desc)" : "\(existing.label)\n\(desc)"
                    } ?? "\(stateID)\n\(desc)"
                    ensureStateNode(stateID, label: combined)
                }
            }
        }

        guard compositeStack.isEmpty else { return nil }
        guard !nodeOrder.isEmpty else { return nil }

        let flowchart = MermaidFlowchart(
            direction: direction,
            nodes: nodeOrder.compactMap { nodeMap[$0] },
            edges: edges,
            subgraphs: subgraphs
        )
        return MermaidStateDiagram(title: title, flowchart: flowchart)
    }

    private static func parseStateAlias(_ head: String) -> (id: String, title: String) {
        if let asRange = head.range(of: " as ", options: [.caseInsensitive]) {
            let title = normalizeLabel(String(head[..<asRange.lowerBound]))
            let id = String(head[asRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (id.isEmpty ? title : id, title)
        }
        let clean = normalizeLabel(head)
        return (clean, clean)
    }

    // MARK: - Class Diagram Parser

    private static func parseClassDiagram(lines: [String]) -> MermaidClassDiagram? {
        var classMap: [String: MermaidClassNode] = [:]
        var classOrder: [String] = []
        var relations: [MermaidClassRelation] = []
        var activeClassID: String? = nil

        func ensureClass(_ id: String, displayName: String? = nil) {
            let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty else { return }
            if var existing = classMap[cleanID] {
                if let displayName, !displayName.isEmpty {
                    existing.displayName = displayName
                }
                classMap[cleanID] = existing
            } else {
                classMap[cleanID] = MermaidClassNode(
                    id: cleanID,
                    displayName: displayName ?? cleanID,
                    stereotype: nil,
                    members: []
                )
                classOrder.append(cleanID)
            }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let lower = trimmed.lowercased()

            if let currentID = activeClassID {
                if trimmed == "}" {
                    activeClassID = nil
                } else if trimmed.hasPrefix("<<") && trimmed.hasSuffix(">>") {
                    classMap[currentID]?.stereotype = trimmed
                } else {
                    classMap[currentID]?.members.append(trimmed)
                }
                continue
            }

            if lower.hasPrefix("direction ") || lower.hasPrefix("note ") || lower.hasPrefix("namespace ") || trimmed == "}" {
                continue
            }

            if lower.hasPrefix("class ") {
                let rest = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if rest.hasSuffix("{") {
                    let head = String(rest.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                    let id = head.split(separator: " ").first.map(String.init) ?? head
                    ensureClass(id)
                    activeClassID = id
                } else if let open = rest.firstIndex(of: "["), let close = rest.lastIndex(of: "]"), open < close {
                    let id = String(rest[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let display = normalizeLabel(String(rest[rest.index(after: open)..<close]))
                    ensureClass(id, displayName: display)
                } else {
                    ensureClass(rest)
                }
                continue
            }

            if let rel = parseClassRelation(trimmed) {
                ensureClass(rel.from)
                ensureClass(rel.to)
                relations.append(rel)
                continue
            }

            if let colonIdx = trimmed.firstIndex(of: ":") {
                let id = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let member = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty, !member.isEmpty {
                    ensureClass(id)
                    classMap[id]?.members.append(member)
                }
            }
        }

        guard activeClassID == nil else { return nil }
        guard !classOrder.isEmpty,
              classOrder.count <= MermaidSafetyLimits.maxGraphNodes,
              relations.count <= MermaidSafetyLimits.maxGraphEdges else { return nil }
        return MermaidClassDiagram(classes: classOrder.compactMap { classMap[$0] }, relations: relations)
    }

    private static func parseClassRelation(_ line: String) -> MermaidClassRelation? {
        let ops: [(token: String, kind: MermaidClassRelationKind, reversed: Bool)] = [
            ("<|--", .inheritance, true),
            ("--|>", .inheritance, false),
            ("<|..", .realization, true),
            ("..|>", .realization, false),
            ("*--", .composition, false),
            ("--*", .composition, true),
            ("o--", .aggregation, false),
            ("--o", .aggregation, true),
            ("..>", .dependency, false),
            ("<..", .dependency, true),
            ("-->", .association, false),
            ("<--", .association, true),
            ("--", .link, false),
            ("..", .dependency, false),
        ]

        var body = line
        var label: String? = nil
        if let colonIdx = line.firstIndex(of: ":") {
            body = String(line[..<colonIdx])
            let lbl = normalizeLabel(String(line[line.index(after: colonIdx)...]))
            if !lbl.isEmpty { label = lbl }
        }

        for candidate in ops {
            if let range = body.range(of: candidate.token) {
                let lhs = stripCardinality(String(body[..<range.lowerBound]))
                let rhs = stripCardinality(String(body[range.upperBound...]))
                guard !lhs.isEmpty, !rhs.isEmpty else { continue }
                let from = candidate.reversed ? rhs : lhs
                let to = candidate.reversed ? lhs : rhs
                return MermaidClassRelation(from: from, to: to, kind: candidate.kind, label: label)
            }
        }
        return nil
    }

    private static func stripCardinality(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("\"") {
            if let endQuote = s.dropFirst().firstIndex(of: "\"") {
                s = String(s[s.index(after: endQuote)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if s.hasSuffix("\"") {
            if let startQuote = s.dropLast().lastIndex(of: "\"") {
                s = String(s[..<startQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    // MARK: - ER Diagram Parser

    private static func parseERDiagram(lines: [String]) -> MermaidERDiagram? {
        var entityMap: [String: MermaidEREntity] = [:]
        var entityOrder: [String] = []
        var relations: [MermaidERRelation] = []
        var activeEntity: String? = nil

        func ensureEntity(_ name: String) {
            let clean = normalizeLabel(name)
            guard !clean.isEmpty else { return }
            if entityMap[clean] == nil {
                entityMap[clean] = MermaidEREntity(name: clean, attributes: [])
                entityOrder.append(clean)
            }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if let entity = activeEntity {
                if trimmed == "}" {
                    activeEntity = nil
                } else {
                    let tokens = splitWhitespaceOutsideQuotes(trimmed)
                    if tokens.count >= 2 {
                        let key = tokens.count >= 3 && ["PK", "FK", "UK"].contains(tokens[2].uppercased())
                            ? tokens[2].uppercased()
                            : nil
                        entityMap[entity]?.attributes.append(
                            MermaidERAttribute(type: tokens[0], name: tokens[1], key: key)
                        )
                    }
                }
                continue
            }

            if trimmed.hasSuffix("{") {
                let entityName = String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                ensureEntity(entityName)
                activeEntity = normalizeLabel(entityName)
                continue
            }

            if let rel = parseERRelation(trimmed) {
                ensureEntity(rel.from)
                ensureEntity(rel.to)
                relations.append(rel)
            }
        }

        guard activeEntity == nil else { return nil }
        guard !entityOrder.isEmpty,
              entityOrder.count <= MermaidSafetyLimits.maxGraphNodes,
              relations.count <= MermaidSafetyLimits.maxGraphEdges else { return nil }
        return MermaidERDiagram(entities: entityOrder.compactMap { entityMap[$0] }, relations: relations)
    }

    private static func parseERRelation(_ line: String) -> MermaidERRelation? {
        let body: String
        let label: String
        if let colonIdx = line.firstIndex(of: ":") {
            body = String(line[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            label = normalizeLabel(String(line[line.index(after: colonIdx)...]))
        } else {
            body = line
            label = ""
        }
        let tokens = splitWhitespaceOutsideQuotes(body)
        guard tokens.count == 3 else { return nil }
        let card = tokens[1]
        guard card.contains("--") || card.contains("..") else { return nil }
        return MermaidERRelation(
            from: normalizeLabel(tokens[0]),
            to: normalizeLabel(tokens[2]),
            cardinality: card,
            label: label
        )
    }

    // MARK: - Pie Chart Parser

    private static func parsePieChart(headerLine: String, lines: [String]) -> MermaidPieChart? {
        var showData = headerLine.lowercased().contains("showdata")
        var title: String? = nil

        if let titleRange = headerLine.range(of: "title ", options: [.caseInsensitive]) {
            let t = normalizeLabel(String(headerLine[titleRange.upperBound...]))
            if !t.isEmpty { title = t }
        }

        var slices: [MermaidPieSlice] = []
        var runningTotal: Double = 0
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let lower = trimmed.lowercased()
            if lower == "showdata" {
                showData = true
                continue
            }
            if lower.hasPrefix("title ") {
                let t = normalizeLabel(String(trimmed.dropFirst(6)))
                if !t.isEmpty { title = t }
                continue
            }
            if let colonIdx = trimmed.lastIndex(of: ":") {
                let rawLabel = String(trimmed[..<colonIdx])
                let rawVal = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanLabel = normalizeLabel(rawLabel)
                if !cleanLabel.isEmpty,
                   let value = Double(rawVal),
                   value.isFinite,
                   value > 0,
                   slices.count < MermaidSafetyLimits.maxPieSlices {
                    let nextTotal = runningTotal + value
                    guard nextTotal.isFinite else { return nil }
                    runningTotal = nextTotal
                    slices.append(MermaidPieSlice(label: cleanLabel, value: value))
                }
            }
        }

        guard !slices.isEmpty, runningTotal.isFinite, runningTotal > 0 else { return nil }
        return MermaidPieChart(title: title, showData: showData, slices: slices)
    }
}

// MARK: - Graph Layout Engine (Flowchart / State / Class / ER)

struct GraphBoxNode: Sendable {
    var id: String
    var title: String
    var subtitleLines: [String]
    var wrappedTitleLines: [String] = []
    var wrappedSubtitleLines: [String] = []
    var compartmentHeaderHeight: CGFloat = 0
    var shape: MermaidNodeShape
    var isStartTerminal: Bool
    var isEndTerminal: Bool
    var size: CGSize
    var frame: CGRect = .zero
    var layer: Int = 0
}

struct GraphBoxEdge: Sendable {
    var from: String
    var to: String
    var label: String?
    var style: MermaidEdgeStyle
    var hasArrow: Bool
}

struct GraphBoxSubgraph: Sendable {
    var id: String
    var title: String
    var parentID: String? = nil
    var nodeIDs: [String]
    var frame: CGRect = .zero
}

struct GraphCubicSegment: Sendable {
    var start: CGPoint
    var c1: CGPoint
    var c2: CGPoint
    var end: CGPoint
}

struct RoutedGraphEdge: Sendable {
    var edgeIndex: Int
    var from: String
    var to: String
    var label: String?
    var wrappedLabel: String?
    var style: MermaidEdgeStyle
    var hasArrow: Bool
    var segments: [GraphCubicSegment]
    var endPoint: CGPoint
    var endTangent: CGPoint
    var labelPoint: CGPoint?
    var pillRect: CGRect?
}

struct GraphLayoutResult: Sendable {
    var nodes: [GraphBoxNode]
    var nodeIndex: [String: Int]
    var edges: [GraphBoxEdge]
    var routedEdges: [RoutedGraphEdge]
    var subgraphs: [GraphBoxSubgraph]
    var canvasSize: CGSize
    var direction: MermaidFlowDirection
    var selectableLabels: [MermaidSelectableLabel] = []
}

enum MermaidGraphLayoutEngine {
    private struct TopologicalRankResult: Sendable {
        let nodeIndex: [String: Int]
        let incoming: [Int: [Int]]
        let dagOutgoing: [Int: [Int]]
        let nodeLayers: [Int]
        let layers: [[Int]]
        let maxLayer: Int
    }

    static func resolvedNodeTextMaxWidth(
        availableWidth: CGFloat?,
        direction: MermaidFlowDirection,
        shape: MermaidNodeShape,
        layerCount: Int,
        nodesInLayer: Int,
        hasSubgraphs: Bool,
        hasLabeledEdges: Bool
    ) -> CGFloat {
        let baseDefault: CGFloat = 260
        let baseMin: CGFloat = 168
        let rawBoxMax: CGFloat

        if let availableWidth, availableWidth.isFinite, availableWidth > 60 {
            let cardPadding: CGFloat = 24
            let canvasOuterPad: CGFloat = hasSubgraphs ? 48 : 44
            let diagramBudget = max(180, availableWidth - cardPadding - canvasOuterPad)

            if direction.isHorizontal {
                let cols = max(1, layerCount)
                let layerGap: CGFloat = hasLabeledEdges ? 70 : 46
                let sgReserve: CGFloat = hasSubgraphs ? min(96, CGFloat(cols) * 24) : 0
                let totalGaps = CGFloat(max(0, cols - 1)) * layerGap + sgReserve
                let perColBox = (diagramBudget - totalGaps) / CGFloat(cols)
                rawBoxMax = min(400, max(baseMin + 28, perColBox))
            } else {
                let cols = max(1, nodesInLayer)
                let sibGap: CGFloat = hasLabeledEdges ? 36 : 28
                let sgReserve: CGFloat = hasSubgraphs ? min(110, CGFloat(cols) * 32) : 0
                let totalGaps = CGFloat(max(0, cols - 1)) * sibGap + sgReserve
                let perColBox = (diagramBudget - totalGaps) / CGFloat(cols)
                if cols == 1 {
                    let singleColCap: CGFloat = min(720, max(540, diagramBudget * 0.78))
                    rawBoxMax = min(singleColCap, max(baseMin + 28, perColBox))
                } else {
                    rawBoxMax = min(480, max(baseMin + 28, perColBox))
                }
            }
        } else {
            rawBoxMax = baseDefault + 28
        }

        switch shape {
        case .rect, .rounded:
            return max(baseMin, rawBoxMax - 26)
        case .stadium:
            return max(baseMin, rawBoxMax - 34)
        case .database:
            return max(baseMin, rawBoxMax - 28)
        case .diamond:
            return min(360, max(150, (rawBoxMax - 32) / 1.45))
        case .circle:
            return max(140, rawBoxMax - 24)
        }
    }

    static func resolvedCompartmentTextMaxWidth(
        availableWidth: CGFloat?,
        direction: MermaidFlowDirection,
        layerCount: Int,
        nodesInLayer: Int
    ) -> CGFloat {
        guard let availableWidth, availableWidth.isFinite, availableWidth > 60 else {
            return 360
        }
        let diagramBudget = max(220, availableWidth - 68)
        if direction.isHorizontal {
            let cols = max(1, layerCount)
            let gaps = CGFloat(max(0, cols - 1)) * 56
            let perCol = (diagramBudget - gaps) / CGFloat(cols) - 26
            return min(400, max(240, perCol))
        } else {
            let cols = max(1, nodesInLayer)
            let gaps = CGFloat(max(0, cols - 1)) * 32
            let perCol = (diagramBudget - gaps) / CGFloat(cols) - 26
            return min(520, max(240, perCol))
        }
    }

    static func resolvedEdgePillMaxWidth(availableWidth: CGFloat?) -> CGFloat {
        guard let availableWidth, availableWidth.isFinite, availableWidth > 60 else {
            return 220
        }
        return min(280, max(164, availableWidth * 0.28))
    }

    static func layoutFlowchart(
        _ flowchart: MermaidFlowchart,
        fontSize: CGFloat,
        fontFamily: String? = nil,
        textStyle: MermaidTextStyle = .default,
        availableWidth: CGFloat? = nil
    ) -> GraphLayoutResult {
        let effectiveStyle = textStyle.merged(fontFamily: fontFamily)
        let edges = flowchart.edges.map {
            GraphBoxEdge(from: $0.from, to: $0.to, label: $0.label, style: $0.style, hasArrow: $0.hasArrow)
        }
        let rank = rankLayers(nodeIDs: flowchart.nodes.map(\.id), edges: edges)
        let layerCount = rank.layers.count
        let hasSubgraphs = !flowchart.subgraphs.isEmpty
        let hasLabeledEdges = edges.contains { !($0.label ?? "").isEmpty }

        let nodes: [GraphBoxNode] = flowchart.nodes.enumerated().map { idx, node in
            if node.isStartTerminal || node.isEndTerminal {
                return GraphBoxNode(
                    id: node.id,
                    title: "",
                    subtitleLines: [],
                    shape: .circle,
                    isStartTerminal: node.isStartTerminal,
                    isEndTerminal: node.isEndTerminal,
                    size: CGSize(width: 24, height: 24)
                )
            }
            let layerIdx = rank.nodeLayers[idx]
            let nodesInLayer = max(1, rank.layers[layerIdx].count)
            let nodeMaxWidth = resolvedNodeTextMaxWidth(
                availableWidth: availableWidth,
                direction: flowchart.direction,
                shape: node.shape,
                layerCount: layerCount,
                nodesInLayer: nodesInLayer,
                hasSubgraphs: hasSubgraphs,
                hasLabeledEdges: hasLabeledEdges
            )
            let canReflowExplicitBreaks = !flowchart.direction.isHorizontal
                && nodesInLayer == 1
                && node.shape != .diamond
                && node.shape != .circle
                && availableWidth != nil
                && nodeMaxWidth >= 380
            let measured = measureSimpleNode(
                label: node.label,
                shape: node.shape,
                fontSize: fontSize,
                maxWidth: nodeMaxWidth,
                textStyle: effectiveStyle,
                reflowExplicitBreaks: canReflowExplicitBreaks
            )
            return GraphBoxNode(
                id: node.id,
                title: node.label,
                subtitleLines: [],
                wrappedTitleLines: measured.wrappedLines,
                shape: node.shape,
                isStartTerminal: false,
                isEndTerminal: false,
                size: measured.size
            )
        }
        let subgraphs = flowchart.subgraphs.map {
            GraphBoxSubgraph(id: $0.id, title: $0.title, parentID: $0.parentID, nodeIDs: $0.nodeIDs)
        }
        return runLayeredLayout(
            nodes: nodes,
            edges: edges,
            subgraphs: subgraphs,
            direction: flowchart.direction,
            fontSize: fontSize,
            textStyle: effectiveStyle,
            availableWidth: availableWidth,
            precomputedRank: rank
        )
    }

    static func layoutClassDiagram(
        _ diagram: MermaidClassDiagram,
        fontSize: CGFloat,
        fontFamily: String? = nil,
        textStyle: MermaidTextStyle = .default,
        availableWidth: CGFloat? = nil
    ) -> GraphLayoutResult {
        let effectiveStyle = textStyle.merged(fontFamily: fontFamily)
        let edges = diagram.relations.map { rel in
            let style: MermaidEdgeStyle = (rel.kind == .dependency || rel.kind == .realization) ? .dashed : .solid
            let hasArrow = rel.kind != .link
            return GraphBoxEdge(from: rel.from, to: rel.to, label: rel.label, style: style, hasArrow: hasArrow)
        }
        let rank = rankLayers(nodeIDs: diagram.classes.map(\.id), edges: edges)
        let nodes: [GraphBoxNode] = diagram.classes.enumerated().map { idx, cls in
            let headerTitle = cls.stereotype.map { "\($0)\n\(cls.displayName)" } ?? cls.displayName
            let maxW = resolvedCompartmentTextMaxWidth(
                availableWidth: availableWidth,
                direction: .td,
                layerCount: rank.layers.count,
                nodesInLayer: max(1, rank.layers[rank.nodeLayers[idx]].count)
            )
            let measured = measureCompartmentNode(
                title: headerTitle,
                lines: cls.members,
                fontSize: fontSize,
                maxContentWidth: maxW,
                textStyle: effectiveStyle
            )
            return GraphBoxNode(
                id: cls.id,
                title: headerTitle,
                subtitleLines: cls.members,
                wrappedTitleLines: measured.wrappedTitleLines,
                wrappedSubtitleLines: measured.wrappedSubtitleLines,
                compartmentHeaderHeight: measured.headerHeight,
                shape: .rect,
                isStartTerminal: false,
                isEndTerminal: false,
                size: measured.size
            )
        }
        return runLayeredLayout(
            nodes: nodes,
            edges: edges,
            subgraphs: [],
            direction: .td,
            fontSize: fontSize,
            textStyle: effectiveStyle,
            availableWidth: availableWidth,
            precomputedRank: rank
        )
    }

    static func layoutERDiagram(
        _ diagram: MermaidERDiagram,
        fontSize: CGFloat,
        fontFamily: String? = nil,
        textStyle: MermaidTextStyle = .default,
        availableWidth: CGFloat? = nil
    ) -> GraphLayoutResult {
        let effectiveStyle = textStyle.merged(fontFamily: fontFamily)
        let edges = diagram.relations.map { rel in
            let isDashed = rel.cardinality.contains("..")
            let edgeText = rel.label.isEmpty ? rel.cardinality : "\(rel.label) (\(rel.cardinality))"
            return GraphBoxEdge(
                from: rel.from,
                to: rel.to,
                label: edgeText,
                style: isDashed ? .dashed : .solid,
                hasArrow: true
            )
        }
        let rank = rankLayers(nodeIDs: diagram.entities.map(\.name), edges: edges)
        let nodes: [GraphBoxNode] = diagram.entities.enumerated().map { idx, entity in
            let attrLines = entity.attributes.map { attr in
                if let key = attr.key {
                    return "\(key)  \(attr.type) \(attr.name)"
                }
                return "\(attr.type) \(attr.name)"
            }
            let maxW = resolvedCompartmentTextMaxWidth(
                availableWidth: availableWidth,
                direction: .lr,
                layerCount: rank.layers.count,
                nodesInLayer: max(1, rank.layers[rank.nodeLayers[idx]].count)
            )
            let measured = measureCompartmentNode(
                title: entity.name,
                lines: attrLines,
                fontSize: fontSize,
                maxContentWidth: maxW,
                textStyle: effectiveStyle
            )
            return GraphBoxNode(
                id: entity.name,
                title: entity.name,
                subtitleLines: attrLines,
                wrappedTitleLines: measured.wrappedTitleLines,
                wrappedSubtitleLines: measured.wrappedSubtitleLines,
                compartmentHeaderHeight: measured.headerHeight,
                shape: .rect,
                isStartTerminal: false,
                isEndTerminal: false,
                size: measured.size
            )
        }
        return runLayeredLayout(
            nodes: nodes,
            edges: edges,
            subgraphs: [],
            direction: .lr,
            fontSize: fontSize,
            textStyle: effectiveStyle,
            availableWidth: availableWidth,
            precomputedRank: rank
        )
    }

    // MARK: - Measurement

    private static func measureSimpleNode(
        label: String,
        shape: MermaidNodeShape,
        fontSize: CGFloat,
        maxWidth: CGFloat,
        textStyle: MermaidTextStyle,
        reflowExplicitBreaks: Bool = false
    ) -> (size: CGSize, wrappedLines: [String]) {
        let font = MermaidTypography.ctFont(size: fontSize, weight: .medium, family: textStyle.fontFamily, textStyle: textStyle)
        let effectiveLabel = reflowExplicitBreaks
            ? reflowExplicitLineBreaksIfRoomy(label, font: font, maxWidth: maxWidth)
            : label
        let lines = wrapText(effectiveLabel, font: font, maxWidth: maxWidth)
        let lineHeight = MermaidTypography.lineHeight(for: font, extra: 2)
        var maxLineWidth: CGFloat = 0
        for line in lines {
            maxLineWidth = max(maxLineWidth, MermaidTypography.measureLineWidth(line, font: font))
        }
        let textW = max(28, ceil(maxLineWidth))
        let textH = max(lineHeight, CGFloat(lines.count) * lineHeight)

        let size: CGSize
        switch shape {
        case .rect, .rounded:
            size = CGSize(width: max(68, textW + 26), height: max(34, textH + 16))
        case .stadium:
            size = CGSize(width: max(76, textW + 34), height: max(34, textH + 16))
        case .database:
            size = CGSize(width: max(78, textW + 28), height: max(46, textH + 26))
        case .diamond:
            size = CGSize(width: max(84, textW * 1.45 + 32), height: max(54, textH * 1.6 + 24))
        case .circle:
            let diameter = max(46, max(textW, textH) + 24)
            size = CGSize(width: diameter, height: diameter)
        }
        return (size, lines)
    }

    private static func measureCompartmentNode(
        title: String,
        lines: [String],
        fontSize: CGFloat,
        maxContentWidth: CGFloat,
        textStyle: MermaidTextStyle
    ) -> (size: CGSize, wrappedTitleLines: [String], wrappedSubtitleLines: [String], headerHeight: CGFloat) {
        let titleFont = MermaidTypography.ctFont(size: fontSize, weight: .semibold, family: textStyle.fontFamily, textStyle: textStyle)
        let bodyFont = MermaidTypography.ctFont(
            size: max(10, fontSize - 1.5),
            weight: .regular,
            design: textStyle.fontFamily == nil ? .monospaced : .default,
            family: textStyle.fontFamily,
            textStyle: textStyle
        )
        var maxW: CGFloat = 0
        let wrappedTitleLines = wrapText(title, font: titleFont, maxWidth: maxContentWidth)
        for tl in wrappedTitleLines {
            maxW = max(maxW, MermaidTypography.measureLineWidth(tl, font: titleFont))
        }
        var wrappedSubtitleLines: [String] = []
        for line in lines {
            let wrapped = wrapText(line, font: bodyFont, maxWidth: maxContentWidth)
            wrappedSubtitleLines.append(contentsOf: wrapped)
            for wl in wrapped {
                maxW = max(maxW, MermaidTypography.measureLineWidth(wl, font: bodyFont))
            }
        }
        let titleLineH = MermaidTypography.lineHeight(for: titleFont, extra: 4)
        let bodyLineH = MermaidTypography.lineHeight(for: bodyFont, extra: 4)
        let titleH = CGFloat(max(1, wrappedTitleLines.count)) * titleLineH + 12
        let bodyH = wrappedSubtitleLines.isEmpty ? 0 : (CGFloat(wrappedSubtitleLines.count) * bodyLineH + 12)
        return (
            size: CGSize(width: max(120, ceil(maxW) + 26), height: max(38, titleH + bodyH)),
            wrappedTitleLines: wrappedTitleLines,
            wrappedSubtitleLines: wrappedSubtitleLines,
            headerHeight: titleH
        )
    }

    static func reflowExplicitLineBreaksIfRoomy(_ text: String, font: CTFont, maxWidth: CGFloat) -> String {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard rawLines.count > 1 else { return text }

        func isListItem(_ line: String, previousIsBullet: Bool) -> Bool {
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ")
                || line.hasPrefix("[ ] ") || line.hasPrefix("[x] ") || line.hasPrefix("[X] ") {
                return true
            }
            if line.hasPrefix("+ ") && previousIsBullet {
                return true
            }
            if let dotIdx = line.firstIndex(of: "."), dotIdx > line.startIndex {
                let prefix = line[..<dotIdx]
                let afterDot = line.index(after: dotIdx)
                if afterDot < line.endIndex, line[afterDot] == " ", prefix.allSatisfy(\.isNumber) {
                    return true
                }
            }
            return false
        }

        func joined(_ current: String, with next: String) -> String {
            guard !current.isEmpty else { return next }
            if current.hasSuffix("：") || current.hasSuffix("（") || current.hasSuffix("(") {
                return current + next
            }
            return current + " " + next
        }

        var merged: [String] = []
        var current = ""
        var currentIsBullet = false

        for line in rawLines {
            if line.isEmpty {
                if !current.isEmpty {
                    merged.append(current)
                    current = ""
                }
                merged.append("")
                currentIsBullet = false
                continue
            }

            let nextIsBullet = isListItem(line, previousIsBullet: currentIsBullet)
            if current.isEmpty {
                current = line
                currentIsBullet = nextIsBullet
                continue
            }

            if nextIsBullet || currentIsBullet {
                merged.append(current)
                current = line
                currentIsBullet = nextIsBullet
                continue
            }

            let candidate = joined(current, with: line)
            if MermaidTypography.measureLineWidth(candidate, font: font) <= maxWidth {
                current = candidate
            } else {
                merged.append(current)
                current = line
            }
        }

        if !current.isEmpty {
            merged.append(current)
        }
        return merged.joined(separator: "\n")
    }

    static func wrapText(_ text: String, font: CTFont, maxWidth: CGFloat) -> [String] {
        let breakAfterChars: Set<Character> = [" ", "\t", "、", "，", "；", "：", "。", ",", ";", "/", "+", "-"]
        let safeMaxWidth = max(12, maxWidth)
        let attrs = [kCTFontAttributeName: font] as CFDictionary
        var result: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.isEmpty {
                result.append("")
                continue
            }
            guard let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, line as CFString, attrs) else {
                result.append(line)
                continue
            }
            let fullLine = CTLineCreateWithAttributedString(attrStr)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let fullWidth = CGFloat(CTLineGetTypographicBounds(fullLine, &ascent, &descent, &leading))
            if !fullWidth.isFinite || fullWidth <= safeMaxWidth {
                result.append(line)
                continue
            }

            let typesetter = CTTypesetterCreateWithAttributedString(attrStr)
            let utf16View = line.utf16
            let totalUTF16 = utf16View.count
            var startIdx = line.startIndex
            var isContinuation = false

            while startIdx < line.endIndex {
                if isContinuation {
                    while startIdx < line.endIndex, line[startIdx].isWhitespace {
                        startIdx = line.index(after: startIdx)
                    }
                    guard startIdx < line.endIndex else { break }
                }

                let startUTF16 = utf16View.distance(
                    from: utf16View.startIndex,
                    to: startIdx.samePosition(in: utf16View) ?? utf16View.endIndex
                )
                guard startUTF16 < totalUTF16 else { break }

                let suggested = CTTypesetterSuggestClusterBreak(typesetter, startUTF16, Double(safeMaxWidth))
                let clampedCount = max(1, min(suggested, totalUTF16 - startUTF16))
                let endUTF16 = startUTF16 + clampedCount

                let rawEndUTF16Idx = utf16View.index(utf16View.startIndex, offsetBy: endUTF16)
                var endIdx = rawEndUTF16Idx.samePosition(in: line)
                    ?? line.index(after: startIdx)
                if endIdx <= startIdx {
                    endIdx = line.index(after: startIdx)
                }

                if endIdx >= line.endIndex {
                    let tail = String(line[startIdx...])
                    let finalPiece = isContinuation ? tail.trimmingCharacters(in: .whitespaces) : tail
                    if !finalPiece.isEmpty {
                        result.append(finalPiece)
                    }
                    break
                }

                let slice = line[startIdx..<endIdx]
                // Prefer breaking at the last whitespace/punctuation so ASCII identifiers stay intact.
                if let splitIdx = slice.lastIndex(where: { breakAfterChars.contains($0) }),
                   slice.distance(from: slice.startIndex, to: splitIdx) >= max(1, slice.count / 3) {
                    let headEnd = slice.index(after: splitIdx)
                    let head = String(slice[..<headEnd]).trimmingCharacters(in: .whitespaces)
                    if !head.isEmpty {
                        result.append(head)
                    }
                    startIdx = headEnd
                } else {
                    let piece = String(slice).trimmingCharacters(in: .whitespaces)
                    if !piece.isEmpty {
                        result.append(piece)
                    }
                    startIdx = endIdx
                }
                isContinuation = true
            }
        }
        return result.isEmpty ? [""] : result
    }

    // MARK: - Cycle-Safe Topological Rank & Barycenter Ordering

    private static func rankLayers(nodeIDs: [String], edges: [GraphBoxEdge]) -> TopologicalRankResult {
        var nodeIndex: [String: Int] = [:]
        for (i, id) in nodeIDs.enumerated() {
            nodeIndex[id] = i
        }

        // Build adjacency & break cycles safely via DFS back-edge removal.
        var outgoing: [Int: [Int]] = [:]
        var incoming: [Int: [Int]] = [:]
        for edge in edges {
            guard let u = nodeIndex[edge.from], let v = nodeIndex[edge.to], u != v else { continue }
            outgoing[u, default: []].append(v)
        }

        var state = Array(repeating: 0, count: nodeIDs.count) // 0=unvisited, 1=visiting, 2=done
        var dagOutgoing: [Int: [Int]] = [:]

        // Iterative DFS to break cycles safely without risking call-stack overflow on deep chains.
        var dfsStack: [(node: Int, nextEdgeIdx: Int)] = []
        var topoPostOrder: [Int] = []
        topoPostOrder.reserveCapacity(nodeIDs.count)

        for startNode in nodeIDs.indices where state[startNode] == 0 {
            state[startNode] = 1
            dfsStack.append((startNode, 0))
            while let top = dfsStack.last {
                let u = top.node
                let neighbors = outgoing[u] ?? []
                if top.nextEdgeIdx < neighbors.count {
                    dfsStack[dfsStack.count - 1].nextEdgeIdx += 1
                    let v = neighbors[top.nextEdgeIdx]
                    if state[v] == 0 {
                        dagOutgoing[u, default: []].append(v)
                        incoming[v, default: []].append(u)
                        state[v] = 1
                        dfsStack.append((v, 0))
                    } else if state[v] == 2 {
                        dagOutgoing[u, default: []].append(v)
                        incoming[v, default: []].append(u)
                    }
                    // state[v] == 1 is a back-edge -> skip for ranking to keep DAG cycle-safe.
                } else {
                    state[u] = 2
                    topoPostOrder.append(u)
                    dfsStack.removeLast()
                }
            }
        }

        // Iterative longest-path rank assignment on DAG (reversed post-order is valid topological order).
        var rankMemo = Array(repeating: 0, count: nodeIDs.count)
        for u in topoPostOrder.reversed() {
            let nextRank = rankMemo[u] + 1
            for v in dagOutgoing[u] ?? [] {
                if nextRank > rankMemo[v] {
                    rankMemo[v] = nextRank
                }
            }
        }

        let maxLayer = rankMemo.max() ?? 0
        var layers: [[Int]] = Array(repeating: [], count: maxLayer + 1)
        for i in nodeIDs.indices {
            layers[rankMemo[i]].append(i)
        }

        return TopologicalRankResult(
            nodeIndex: nodeIndex,
            incoming: incoming,
            dagOutgoing: dagOutgoing,
            nodeLayers: rankMemo,
            layers: layers,
            maxLayer: maxLayer
        )
    }

    private static func runLayeredLayout(
        nodes inputNodes: [GraphBoxNode],
        edges: [GraphBoxEdge],
        subgraphs inputSubgraphs: [GraphBoxSubgraph],
        direction: MermaidFlowDirection,
        fontSize: CGFloat,
        textStyle: MermaidTextStyle = .default,
        availableWidth: CGFloat? = nil,
        precomputedRank: TopologicalRankResult? = nil
    ) -> GraphLayoutResult {
        var nodes = inputNodes
        let rank = precomputedRank ?? rankLayers(nodeIDs: nodes.map(\.id), edges: edges)
        let nodeIndex = rank.nodeIndex
        let incoming = rank.incoming
        let dagOutgoing = rank.dagOutgoing
        for i in nodes.indices {
            nodes[i].layer = rank.nodeLayers[i]
        }
        let maxLayer = rank.maxLayer
        var layers = rank.layers

        // Barycenter ordering sweeps to minimize edge crossings.
        if maxLayer > 0 {
            for _ in 0..<4 {
                for layerIdx in 1...maxLayer {
                    let prevPos = positionMap(layers[layerIdx - 1])
                    layers[layerIdx].sort { a, b in
                        barycenter(for: a, neighbors: incoming[a] ?? [], positions: prevPos, fallback: a)
                            < barycenter(for: b, neighbors: incoming[b] ?? [], positions: prevPos, fallback: b)
                    }
                }
                for layerIdx in (0..<maxLayer).reversed() {
                    let nextPos = positionMap(layers[layerIdx + 1])
                    layers[layerIdx].sort { a, b in
                        barycenter(for: a, neighbors: dagOutgoing[a] ?? [], positions: nextPos, fallback: a)
                            < barycenter(for: b, neighbors: dagOutgoing[b] ?? [], positions: nextPos, fallback: b)
                    }
                }
            }
        }

        // Reverse layer traversal for BT / RL directions.
        let orderedLayerIndices: [Int] = direction.isReversed ? Array((0...maxLayer).reversed()) : Array(0...maxLayer)
        var posOfLayer: [Int: Int] = [:]
        for (posIdx, layerIdx) in orderedLayerIndices.enumerated() {
            posOfLayer[layerIdx] = posIdx
        }

        let hasLabeledEdges = edges.contains(where: { !($0.label ?? "").isEmpty })
        var outLabeledCounts: [Int: Int] = [:]
        var inLabeledCounts: [Int: Int] = [:]
        var pairCounts: [String: Int] = [:]
        for edge in edges {
            guard let u = nodeIndex[edge.from], let v = nodeIndex[edge.to], u != v else { continue }
            let key = "\(u)->\(v)"
            pairCounts[key, default: 0] += 1
            if !(edge.label ?? "").isEmpty {
                outLabeledCounts[u, default: 0] += 1
                inLabeledCounts[v, default: 0] += 1
            }
        }
        let hasMultiLabeledFan = outLabeledCounts.values.contains(where: { $0 >= 2 })
            || inLabeledCounts.values.contains(where: { $0 >= 2 })
            || pairCounts.values.contains(where: { $0 >= 2 })

        let baseLayerGap: CGFloat = hasLabeledEdges ? (hasMultiLabeledFan ? 82 : 70) : 46
        let siblingGap: CGFloat = hasLabeledEdges ? (hasMultiLabeledFan ? 44 : 36) : 28

        // Measure each layer's primary thickness.
        var layerThickness: [CGFloat] = []
        var layerCrossSpan: [CGFloat] = []
        for layerIdx in orderedLayerIndices {
            let ids = layers[layerIdx]
            let thick = ids.map { direction.isHorizontal ? nodes[$0].size.width : nodes[$0].size.height }.max() ?? 40
            let crossSum = ids.reduce(CGFloat(0)) { acc, idx in
                acc + (direction.isHorizontal ? nodes[idx].size.height : nodes[idx].size.width)
            } + CGFloat(max(0, ids.count - 1)) * siblingGap
            layerThickness.append(thick)
            layerCrossSpan.append(crossSum)
        }

        // Fast path when no subgraphs exist (plain flowcharts, class/ER diagrams).
        if inputSubgraphs.isEmpty {
            let outerPad: CGFloat = 22
            let maxCrossSpan = max(layerCrossSpan.max() ?? 120, 120)

            var primaryCursor = outerPad
            for (posIdx, layerIdx) in orderedLayerIndices.enumerated() {
                let ids = layers[layerIdx]
                let thick = layerThickness[posIdx]
                let span = layerCrossSpan[posIdx]
                var crossCursor = outerPad + (maxCrossSpan - span) * 0.5

                for idx in ids {
                    let sz = nodes[idx].size
                    if direction.isHorizontal {
                        let x = primaryCursor + (thick - sz.width) * 0.5
                        let y = crossCursor
                        nodes[idx].frame = CGRect(origin: CGPoint(x: x, y: y), size: sz)
                        crossCursor += sz.height + siblingGap
                    } else {
                        let x = crossCursor
                        let y = primaryCursor + (thick - sz.height) * 0.5
                        nodes[idx].frame = CGRect(origin: CGPoint(x: x, y: y), size: sz)
                        crossCursor += sz.width + siblingGap
                    }
                }
                primaryCursor += thick + baseLayerGap
            }

            return finalizeGraphLayout(
                nodes: nodes,
                nodeIndex: nodeIndex,
                edges: edges,
                subgraphs: [],
                posOfLayer: posOfLayer,
                direction: direction,
                textStyle: textStyle,
                availableWidth: availableWidth
            )
        }

        // Subgraph-aware hierarchical layout:
        // 1. Build subgraph tree, depth, and node ownership (deepest subgraph wins).
        var subgraphs = inputSubgraphs
        var sgIndexByID: [String: Int] = [:]
        for (idx, sg) in subgraphs.enumerated() {
            if sgIndexByID[sg.id] == nil {
                sgIndexByID[sg.id] = idx
            }
        }
        var parentOfSg: [Int?] = Array(repeating: nil, count: subgraphs.count)
        for idx in subgraphs.indices {
            if let pid = subgraphs[idx].parentID, let pIdx = sgIndexByID[pid], pIdx != idx {
                // Verify assigning `pIdx` as parent does not introduce a cycle.
                var cursor: Int? = pIdx
                var createsCycle = false
                var steps = 0
                while let ancestor = cursor, steps <= subgraphs.count {
                    if ancestor == idx {
                        createsCycle = true
                        break
                    }
                    cursor = parentOfSg[ancestor]
                    steps += 1
                }
                if !createsCycle {
                    parentOfSg[idx] = pIdx
                }
            }
        }
        var depthOfSg = Array(repeating: 0, count: subgraphs.count)
        for idx in subgraphs.indices {
            var d = 0
            var cur = parentOfSg[idx]
            var seen: Set<Int> = [idx]
            while let p = cur, !seen.contains(p) {
                seen.insert(p)
                d += 1
                cur = parentOfSg[p]
            }
            depthOfSg[idx] = d
        }

        // Assign each node to its deepest containing subgraph.
        var ownerSubgraph: [Int?] = Array(repeating: nil, count: nodes.count)
        for sgIdx in subgraphs.indices.sorted(by: {
            if depthOfSg[$0] != depthOfSg[$1] { return depthOfSg[$0] > depthOfSg[$1] }
            return $0 < $1
        }) {
            for nodeID in subgraphs[sgIdx].nodeIDs {
                if let nIdx = nodeIndex[nodeID], ownerSubgraph[nIdx] == nil {
                    ownerSubgraph[nIdx] = sgIdx
                }
            }
        }

        var directNodesOfSg: [[Int]] = Array(repeating: [], count: subgraphs.count)
        var rootDirectNodes: [Int] = []
        for nIdx in nodes.indices {
            if let sgIdx = ownerSubgraph[nIdx] {
                directNodesOfSg[sgIdx].append(nIdx)
            } else {
                rootDirectNodes.append(nIdx)
            }
        }

        var childrenOfSg: [[Int]] = Array(repeating: [], count: subgraphs.count)
        var rootSubgraphs: [Int] = []
        for sgIdx in subgraphs.indices {
            if let pIdx = parentOfSg[sgIdx] {
                childrenOfSg[pIdx].append(sgIdx)
            } else {
                rootSubgraphs.append(sgIdx)
            }
        }

        // Compute recursive node membership and primary-axis position bounds per subgraph.
        var allNodesOfSg: [[Int]] = Array(repeating: [], count: subgraphs.count)
        var sgMinPos: [Int?] = Array(repeating: nil, count: subgraphs.count)
        var sgMaxPos: [Int?] = Array(repeating: nil, count: subgraphs.count)
        var sgOrderKey: [Int] = Array(repeating: Int.max, count: subgraphs.count)

        let bottomUpIndices = subgraphs.indices.sorted {
            if depthOfSg[$0] != depthOfSg[$1] { return depthOfSg[$0] > depthOfSg[$1] }
            return $0 > $1
        }
        for sgIdx in bottomUpIndices {
            var collected = directNodesOfSg[sgIdx]
            for child in childrenOfSg[sgIdx] {
                collected.append(contentsOf: allNodesOfSg[child])
            }
            allNodesOfSg[sgIdx] = collected
            if !collected.isEmpty {
                sgOrderKey[sgIdx] = collected.min() ?? Int.max
                let positions = collected.compactMap { posOfLayer[nodes[$0].layer] }
                sgMinPos[sgIdx] = positions.min()
                sgMaxPos[sgIdx] = positions.max()
            }
        }

        let sgPadX: CGFloat = 16
        let sgPadTop: CGFloat = 28
        let sgPadBottom: CGFloat = 14
        let interSubgraphGap: CGFloat = 20
        let sgTitleFont = MermaidTypography.ctFont(size: 10.5, weight: .semibold, family: textStyle.fontFamily, textStyle: textStyle)
        let sgTitleMinWidths: [CGFloat] = subgraphs.map { sg in
            let w = MermaidTypography.measureLineWidth(sg.title, font: sgTitleFont)
            return ceil(w) + 22
        }

        let primaryStartPad = direction.isHorizontal ? sgPadX : sgPadTop
        let primaryEndPad = direction.isHorizontal ? sgPadX : sgPadBottom

        func maxEnterPad(at posIdx: Int, in sgIndices: [Int], visited: inout Set<Int>, depth: Int = 0) -> CGFloat {
            guard depth < MermaidSafetyLimits.maxSubgraphDepth else { return 0 }
            var best: CGFloat = 0
            for s in sgIndices where sgMinPos[s] != nil {
                guard visited.insert(s).inserted else { continue }
                let childPad = maxEnterPad(at: posIdx, in: childrenOfSg[s], visited: &visited, depth: depth + 1)
                visited.remove(s)
                let ownPad = (sgMinPos[s] == posIdx) ? primaryStartPad : 0
                if ownPad > 0 || childPad > 0 {
                    best = max(best, ownPad + childPad)
                }
            }
            return best
        }

        func maxExitPad(at posIdx: Int, in sgIndices: [Int], visited: inout Set<Int>, depth: Int = 0) -> CGFloat {
            guard depth < MermaidSafetyLimits.maxSubgraphDepth else { return 0 }
            var best: CGFloat = 0
            for s in sgIndices where sgMaxPos[s] != nil {
                guard visited.insert(s).inserted else { continue }
                let childPad = maxExitPad(at: posIdx, in: childrenOfSg[s], visited: &visited, depth: depth + 1)
                visited.remove(s)
                let ownPad = (sgMaxPos[s] == posIdx) ? primaryEndPad : 0
                if ownPad > 0 || childPad > 0 {
                    best = max(best, ownPad + childPad)
                }
            }
            return best
        }

        // Barycenter rank lookup for ordering sibling nodes inside the same layer & container.
        var baryRank: [Int: Int] = [:]
        for layerList in layers {
            for (rank, nIdx) in layerList.enumerated() {
                baryRank[nIdx] = rank
            }
        }

        // 2. Primary-axis layer placement (layer-by-layer so title overhang on LR/RL is exact).
        let outerPad: CGFloat = 24
        var primaryStart = Array(repeating: CGFloat(0), count: orderedLayerIndices.count)
        var nodePrimaryOrigin = Array(repeating: CGFloat(0), count: nodes.count)

        func placePrimaryNodes(for posIdx: Int) {
            let layerIdx = orderedLayerIndices[posIdx]
            let thick = layerThickness[posIdx]
            for nIdx in layers[layerIdx] {
                let sz = direction.isHorizontal ? nodes[nIdx].size.width : nodes[nIdx].size.height
                nodePrimaryOrigin[nIdx] = primaryStart[posIdx] + (thick - sz) * 0.5
            }
        }

        if !orderedLayerIndices.isEmpty {
            var padVisited: Set<Int> = []
            primaryStart[0] = outerPad + maxEnterPad(at: 0, in: rootSubgraphs, visited: &padVisited)
            placePrimaryNodes(for: 0)

            for posIdx in 1..<orderedLayerIndices.count {
                padVisited.removeAll(keepingCapacity: true)
                let exitPad = maxExitPad(at: posIdx - 1, in: rootSubgraphs, visited: &padVisited)
                padVisited.removeAll(keepingCapacity: true)
                let enterPad = maxEnterPad(at: posIdx, in: rootSubgraphs, visited: &padVisited)

                // If any horizontal subgraph ends at `posIdx - 1` and its title exceeds its node span,
                // reserve the rightward overhang so the subgraph box doesn't intrude into `posIdx`.
                var titleOverhang: CGFloat = 0
                if direction.isHorizontal {
                    for s in subgraphs.indices where sgMaxPos[s] == posIdx - 1 && !allNodesOfSg[s].isEmpty {
                        let minX = allNodesOfSg[s].map { nodePrimaryOrigin[$0] }.min() ?? 0
                        let maxX = allNodesOfSg[s].map { nodePrimaryOrigin[$0] + nodes[$0].size.width }.max() ?? 0
                        let depthBoost = CGFloat(depthOfSg[s]) * sgPadX
                        let naturalWidth = (maxX - minX) + sgPadX * 2
                        let extra = sgTitleMinWidths[s] - naturalWidth
                        if extra > 0 {
                            titleOverhang = max(titleOverhang, extra + depthBoost)
                        }
                    }
                }

                let requiredClearance = (exitPad > 0 || enterPad > 0 || titleOverhang > 0)
                    ? (exitPad + titleOverhang + enterPad + interSubgraphGap)
                    : 0
                let gap = max(baseLayerGap, requiredClearance)
                primaryStart[posIdx] = primaryStart[posIdx - 1] + layerThickness[posIdx - 1] + gap
                placePrimaryNodes(for: posIdx)
            }
        }

        // 3. Cross-axis recursive lane/band placement.
        struct CrossContainerResult {
            var offsets: [Int: CGFloat] // nodeIdx -> relative cross origin inside container's inner area
            var innerSpan: CGFloat
            var totalSpan: CGFloat
            var innerOffset: CGFloat // shift from container outer start to inner start
        }

        enum LaneItem {
            case node(Int)
            case subgraph(Int)

            var isSubgraph: Bool {
                if case .subgraph = self { return true }
                return false
            }
        }

        struct CrossLane {
            var occupied: [(Int, Int)] = []
            var items: [(item: LaneItem, orderKey: Int, minPos: Int, maxPos: Int, crossSize: CGFloat)] = []
            var maxCrossSize: CGFloat = 0
            var hasSubgraph: Bool = false
        }

        func nodeCrossSize(_ nIdx: Int) -> CGFloat {
            direction.isHorizontal ? nodes[nIdx].size.height : nodes[nIdx].size.width
        }

        func layoutCrossContainer(_ sgIdx: Int?, visiting: inout Set<Int>, depth: Int = 0) -> CrossContainerResult {
            guard depth <= MermaidSafetyLimits.maxSubgraphDepth else {
                return CrossContainerResult(offsets: [:], innerSpan: 0, totalSpan: 0, innerOffset: 0)
            }
            if let sgIdx {
                guard visiting.insert(sgIdx).inserted else {
                    return CrossContainerResult(offsets: [:], innerSpan: 0, totalSpan: 0, innerOffset: 0)
                }
            }
            defer {
                if let sgIdx { visiting.remove(sgIdx) }
            }

            let directNodes = sgIdx.map { directNodesOfSg[$0] } ?? rootDirectNodes
            let activeChildren = (sgIdx.map { childrenOfSg[$0] } ?? rootSubgraphs)
                .filter { !visiting.contains($0) && !allNodesOfSg[$0].isEmpty && sgMinPos[$0] != nil && sgMaxPos[$0] != nil }

            var offsets: [Int: CGFloat] = [:]
            let innerSpan: CGFloat

            if activeChildren.isEmpty {
                // Leaf container: group direct nodes by layer, order by barycenter, center each layer.
                var byPos: [Int: [Int]] = [:]
                for nIdx in directNodes {
                    let p = posOfLayer[nodes[nIdx].layer] ?? 0
                    byPos[p, default: []].append(nIdx)
                }
                var spanByPos: [Int: CGFloat] = [:]
                for (p, list) in byPos {
                    let sorted = list.sorted { (baryRank[$0] ?? $0) < (baryRank[$1] ?? $1) }
                    byPos[p] = sorted
                    let sum = sorted.reduce(CGFloat(0)) { $0 + nodeCrossSize($1) }
                        + CGFloat(max(0, sorted.count - 1)) * siblingGap
                    spanByPos[p] = sum
                }
                let maxSpan = spanByPos.values.max() ?? 0
                innerSpan = maxSpan
                for (p, list) in byPos {
                    let span = spanByPos[p] ?? 0
                    var cursor = (maxSpan - span) * 0.5
                    for nIdx in list {
                        offsets[nIdx] = cursor
                        cursor += nodeCrossSize(nIdx) + siblingGap
                    }
                }
            } else {
                var childResults: [Int: CrossContainerResult] = [:]
                for child in activeChildren {
                    childResults[child] = layoutCrossContainer(child, visiting: &visiting, depth: depth + 1)
                }

                var entries: [(item: LaneItem, orderKey: Int, minPos: Int, maxPos: Int, crossSize: CGFloat)] = []
                for child in activeChildren {
                    if let minP = sgMinPos[child], let maxP = sgMaxPos[child], let res = childResults[child] {
                        entries.append((.subgraph(child), sgOrderKey[child], minP, maxP, res.totalSpan))
                    }
                }
                for nIdx in directNodes {
                    let p = posOfLayer[nodes[nIdx].layer] ?? 0
                    entries.append((.node(nIdx), nIdx, p, p, nodeCrossSize(nIdx)))
                }
                entries.sort { $0.orderKey < $1.orderKey }

                var lanes: [CrossLane] = []
                for entry in entries {
                    if let laneIdx = lanes.firstIndex(where: { lane in
                        !lane.occupied.contains(where: { !(entry.maxPos < $0.0 || $0.1 < entry.minPos) })
                    }) {
                        lanes[laneIdx].occupied.append((entry.minPos, entry.maxPos))
                        lanes[laneIdx].items.append(entry)
                        lanes[laneIdx].maxCrossSize = max(lanes[laneIdx].maxCrossSize, entry.crossSize)
                        lanes[laneIdx].hasSubgraph = lanes[laneIdx].hasSubgraph || entry.item.isSubgraph
                    } else {
                        lanes.append(CrossLane(
                            occupied: [(entry.minPos, entry.maxPos)],
                            items: [entry],
                            maxCrossSize: entry.crossSize,
                            hasSubgraph: entry.item.isSubgraph
                        ))
                    }
                }

                var cursor: CGFloat = 0
                for laneIdx in lanes.indices {
                    let laneHeight = lanes[laneIdx].maxCrossSize
                    for entry in lanes[laneIdx].items {
                        let itemStart = cursor + (laneHeight - entry.crossSize) * 0.5
                        switch entry.item {
                        case .node(let nIdx):
                            offsets[nIdx] = itemStart
                        case .subgraph(let child):
                            if let childRes = childResults[child] {
                                for (descIdx, descOffset) in childRes.offsets {
                                    offsets[descIdx] = itemStart + childRes.innerOffset + descOffset
                                }
                            }
                        }
                    }
                    if laneIdx + 1 < lanes.count {
                        let gap = (lanes[laneIdx].hasSubgraph || lanes[laneIdx + 1].hasSubgraph)
                            ? interSubgraphGap
                            : siblingGap
                        cursor += laneHeight + gap
                    } else {
                        cursor += laneHeight
                    }
                }
                innerSpan = cursor
            }

            if let sgIdx {
                if direction.isHorizontal {
                    let total = sgPadTop + innerSpan + sgPadBottom
                    return CrossContainerResult(offsets: offsets, innerSpan: innerSpan, totalSpan: total, innerOffset: sgPadTop)
                } else {
                    let natural = innerSpan + sgPadX * 2
                    let total = max(natural, sgTitleMinWidths[sgIdx])
                    let innerOff = (total - innerSpan) * 0.5
                    return CrossContainerResult(offsets: offsets, innerSpan: innerSpan, totalSpan: total, innerOffset: innerOff)
                }
            } else {
                return CrossContainerResult(offsets: offsets, innerSpan: innerSpan, totalSpan: innerSpan, innerOffset: 0)
            }
        }

        var crossVisiting: Set<Int> = []
        let rootCrossResult = layoutCrossContainer(nil, visiting: &crossVisiting)
        for nIdx in nodes.indices {
            let primary = nodePrimaryOrigin[nIdx]
            let cross = outerPad + (rootCrossResult.offsets[nIdx] ?? 0)
            let sz = nodes[nIdx].size
            if direction.isHorizontal {
                nodes[nIdx].frame = CGRect(origin: CGPoint(x: primary, y: cross), size: sz)
            } else {
                nodes[nIdx].frame = CGRect(origin: CGPoint(x: cross, y: primary), size: sz)
            }
        }

        // 4. Compute subgraph bounding frames bottom-up (wrapping direct nodes + child subgraph frames).
        for sgIdx in bottomUpIndices {
            var unionRect: CGRect? = nil
            for nIdx in directNodesOfSg[sgIdx] {
                unionRect = unionRect.map { $0.union(nodes[nIdx].frame) } ?? nodes[nIdx].frame
            }
            for child in childrenOfSg[sgIdx] where !subgraphs[child].frame.isEmpty {
                unionRect = unionRect.map { $0.union(subgraphs[child].frame) } ?? subgraphs[child].frame
            }
            if let rect = unionRect {
                let rawWidth = rect.width + sgPadX * 2
                let finalWidth = max(rawWidth, sgTitleMinWidths[sgIdx])
                let x = direction.isHorizontal
                    ? (rect.minX - sgPadX)
                    : (rect.midX - finalWidth * 0.5)
                subgraphs[sgIdx].frame = CGRect(
                    x: x,
                    y: rect.minY - sgPadTop,
                    width: finalWidth,
                    height: rect.height + sgPadTop + sgPadBottom
                )
            }
        }

        // Sort subgraphs outer-before-inner for clean layered canvas rendering.
        let sortedSubgraphs = subgraphs.indices.sorted {
            if depthOfSg[$0] != depthOfSg[$1] { return depthOfSg[$0] < depthOfSg[$1] }
            return $0 < $1
        }.map { subgraphs[$0] }
        subgraphs = sortedSubgraphs

        return finalizeGraphLayout(
            nodes: nodes,
            nodeIndex: nodeIndex,
            edges: edges,
            subgraphs: subgraphs,
            posOfLayer: posOfLayer,
            direction: direction,
            textStyle: textStyle,
            availableWidth: availableWidth
        )
    }

    private static func finalizeGraphLayout(
        nodes inputNodes: [GraphBoxNode],
        nodeIndex: [String: Int],
        edges: [GraphBoxEdge],
        subgraphs inputSubgraphs: [GraphBoxSubgraph],
        posOfLayer: [Int: Int],
        direction: MermaidFlowDirection,
        textStyle: MermaidTextStyle = .default,
        availableWidth: CGFloat? = nil
    ) -> GraphLayoutResult {
        var nodes = inputNodes
        var subgraphs = inputSubgraphs

        // 1. Group parallel forward edges so multiple edges between the same (u, v) bow apart.
        var forwardPairIndices: [String: [Int]] = [:]
        for (edgeIdx, edge) in edges.enumerated() {
            guard let u = nodeIndex[edge.from], let v = nodeIndex[edge.to], u != v else { continue }
            let isBack = nodes[v].layer <= nodes[u].layer
            if !isBack {
                forwardPairIndices["\(u)->\(v)", default: []].append(edgeIdx)
            }
        }

        // 2. Route each edge (self-loop, back-edge, skip-layer obstacle detour, parallel bow, or normal S-curve).
        var routedEdges: [RoutedGraphEdge] = []
        var backEdgeCounter = 0
        var selfLoopCountByNode: [Int: Int] = [:]
        var leftTopDetourCounter = 0
        var rightBottomDetourCounter = 0

        for (edgeIdx, edge) in edges.enumerated() {
            guard let uIdx = nodeIndex[edge.from], let vIdx = nodeIndex[edge.to] else { continue }
            let fromFrame = nodes[uIdx].frame
            let toFrame = nodes[vIdx].frame
            let isSelfLoop = (uIdx == vIdx)
            let isBackEdge = (!isSelfLoop && nodes[vIdx].layer <= nodes[uIdx].layer)

            var segments: [GraphCubicSegment] = []
            var endPoint = CGPoint.zero
            var endTangent = CGPoint(x: 0, y: 1)

            if isSelfLoop {
                let loopRank = selfLoopCountByNode[uIdx, default: 0]
                selfLoopCountByNode[uIdx] = loopRank + 1
                let bulge = 34 + CGFloat(loopRank) * 18
                let start = CGPoint(x: fromFrame.maxX, y: fromFrame.midY - 6)
                let end = CGPoint(x: fromFrame.maxX, y: fromFrame.midY + 6)
                let c1 = CGPoint(x: fromFrame.maxX + bulge, y: fromFrame.midY - 20 - CGFloat(loopRank) * 8)
                let c2 = CGPoint(x: fromFrame.maxX + bulge, y: fromFrame.midY + 20 + CGFloat(loopRank) * 8)
                segments = [GraphCubicSegment(start: start, c1: c1, c2: c2, end: end)]
                endPoint = end
                endTangent = CGPoint(x: -1, y: 0)
            } else if isBackEdge {
                let arcOffset = 28 + CGFloat(backEdgeCounter) * 18
                backEdgeCounter += 1
                if direction.isHorizontal {
                    let start = CGPoint(x: fromFrame.midX, y: fromFrame.maxY)
                    let end = CGPoint(x: toFrame.midX, y: toFrame.maxY)
                    let dropY = max(fromFrame.maxY, toFrame.maxY) + arcOffset
                    let c1 = CGPoint(x: start.x, y: dropY)
                    let c2 = CGPoint(x: end.x, y: dropY)
                    segments = [GraphCubicSegment(start: start, c1: c1, c2: c2, end: end)]
                    endPoint = end
                    endTangent = CGPoint(x: 0, y: -1)
                } else {
                    let start = CGPoint(x: fromFrame.maxX, y: fromFrame.midY)
                    let end = CGPoint(x: toFrame.maxX, y: toFrame.midY)
                    let rightX = max(fromFrame.maxX, toFrame.maxX) + arcOffset
                    let c1 = CGPoint(x: rightX, y: start.y)
                    let c2 = CGPoint(x: rightX, y: end.y)
                    segments = [GraphCubicSegment(start: start, c1: c1, c2: c2, end: end)]
                    endPoint = end
                    endTangent = CGPoint(x: -1, y: 0)
                }
            } else {
                let pairKey = "\(uIdx)->\(vIdx)"
                let group = forwardPairIndices[pairKey] ?? [edgeIdx]
                let groupPos = group.firstIndex(of: edgeIdx) ?? 0
                let parallelOffset = CGFloat(groupPos) - CGFloat(group.count - 1) * 0.5
                let hasParallel = group.count > 1

                let fromPos = posOfLayer[nodes[uIdx].layer] ?? 0
                let toPos = posOfLayer[nodes[vIdx].layer] ?? 0
                let minP = min(fromPos, toPos)
                let maxP = max(fromPos, toPos)
                let hasLabel = !(edge.label ?? "").isEmpty

                // Unified axis-projected forward edge routing & obstacle detour for both horizontal (LR/RL) and vertical (TD/BT).
                let isH = direction.isHorizontal
                func pVal(_ pt: CGPoint) -> CGFloat { isH ? pt.x : pt.y }
                func cVal(_ pt: CGPoint) -> CGFloat { isH ? pt.y : pt.x }
                func pMin(_ r: CGRect) -> CGFloat { isH ? r.minX : r.minY }
                func pMax(_ r: CGRect) -> CGFloat { isH ? r.maxX : r.maxY }
                func pMid(_ r: CGRect) -> CGFloat { isH ? r.midX : r.midY }
                func cMin(_ r: CGRect) -> CGFloat { isH ? r.minY : r.minX }
                func cMax(_ r: CGRect) -> CGFloat { isH ? r.maxY : r.maxX }
                func cMid(_ r: CGRect) -> CGFloat { isH ? r.midY : r.midX }
                func cSpan(_ r: CGRect) -> CGFloat { isH ? r.height : r.width }
                func makePt(_ p: CGFloat, _ c: CGFloat) -> CGPoint { isH ? CGPoint(x: p, y: c) : CGPoint(x: c, y: p) }

                let forward = pMid(toFrame) >= pMid(fromFrame)
                let portCap: CGFloat = isH ? 14 : 16
                let portSpread = hasParallel ? parallelOffset * min(portCap, min(cSpan(fromFrame), cSpan(toFrame)) * 0.25) : 0
                var start = makePt(forward ? pMax(fromFrame) : pMin(fromFrame), cMid(fromFrame) + portSpread)
                let end = makePt(forward ? pMin(toFrame) : pMax(toFrame), cMid(toFrame) + portSpread)

                let intermediateIndices: [Int] = (maxP - minP > 1)
                    ? nodes.indices.filter { idx in
                        guard idx != uIdx && idx != vIdx, let p = posOfLayer[nodes[idx].layer] else { return false }
                        return p > minP && p < maxP
                    }
                    : []
                let hitInset = isH ? CGSize(width: -6, height: -18) : CGSize(width: -18, height: -6)
                let blocking = intermediateIndices.filter {
                    segmentIntersectsRect(start, end, nodes[$0].frame.insetBy(dx: hitInset.width, dy: hitInset.height))
                }

                if !blocking.isEmpty {
                    var blockingUnion = nodes[blocking[0]].frame
                    for idx in blocking.dropFirst() {
                        blockingUnion = blockingUnion.union(nodes[idx].frame)
                    }
                    let clearance: CGFloat = hasLabel ? (isH ? 36 : 40) : 24
                    var negC = cMin(blockingUnion) - clearance
                    var posC = cMax(blockingUnion) + clearance

                    var changed = true
                    var guardIter = 0
                    while changed && guardIter < intermediateIndices.count + 4 {
                        changed = false
                        guardIter += 1
                        for idx in intermediateIndices {
                            let f = nodes[idx].frame
                            if negC >= cMin(f) - 18 && negC <= cMax(f) + 18 {
                                negC = cMin(f) - clearance
                                changed = true
                            }
                            if posC >= cMin(f) - 18 && posC <= cMax(f) + 18 {
                                posC = cMax(f) + clearance
                                changed = true
                            }
                        }
                    }

                    let negCost = abs(cVal(start) - negC) + abs(cVal(end) - negC)
                    let posCost = abs(cVal(start) - posC) + abs(cVal(end) - posC)
                    let chooseNeg = (negCost < posCost) || (abs(negCost - posCost) < 1 && cVal(end) <= cVal(start))
                    let detourStep: CGFloat = isH ? 24 : 26
                    let chosenC: CGFloat
                    if chooseNeg {
                        chosenC = negC - CGFloat(leftTopDetourCounter) * detourStep
                        leftTopDetourCounter += 1
                    } else {
                        chosenC = posC + CGFloat(rightBottomDetourCounter) * detourStep
                        rightBottomDetourCounter += 1
                    }

                    let exitedSide = nodes[uIdx].shape == .diamond || abs(chosenC - cMid(fromFrame)) > cSpan(fromFrame) * 0.45
                    if exitedSide {
                        start = makePt(pMid(fromFrame), chosenC < cMid(fromFrame) ? cMin(fromFrame) : cMax(fromFrame))
                    }
                    let apex = makePt(pMid(blockingUnion), chosenC)
                    let c1 = exitedSide
                        ? makePt(pVal(start), chosenC)
                        : makePt(pVal(start) + (pVal(apex) - pVal(start)) * 0.25, cVal(start) + (chosenC - cVal(start)) * 0.7)
                    let c2 = makePt(pVal(apex) - (pVal(apex) - pVal(start)) * 0.45, chosenC)
                    let c3 = makePt(pVal(apex) + (pVal(end) - pVal(apex)) * 0.45, chosenC)
                    let c4 = makePt(pVal(end) - (pVal(end) - pVal(apex)) * 0.45, cVal(end))
                    segments = [
                        GraphCubicSegment(start: start, c1: c1, c2: c2, end: apex),
                        GraphCubicSegment(start: apex, c1: c3, c2: c4, end: end)
                    ]
                    endPoint = end
                    let t = CGPoint(x: end.x - c4.x, y: end.y - c4.y)
                    endTangent = hypot(t.x, t.y) > 0.01 ? t : CGPoint(x: end.x - apex.x, y: end.y - apex.y)
                } else {
                    let dp = (pVal(end) - pVal(start)) * 0.45
                    let bowC = hasParallel ? parallelOffset * (isH ? 46 : 52) : 0
                    let c1 = makePt(pVal(start) + dp, cVal(start) + bowC)
                    let c2 = makePt(pVal(end) - dp, cVal(end) + bowC)
                    segments = [GraphCubicSegment(start: start, c1: c1, c2: c2, end: end)]
                    endPoint = end
                    let t = CGPoint(x: end.x - c2.x, y: end.y - c2.y)
                    endTangent = hypot(t.x, t.y) > 0.01 ? t : CGPoint(x: end.x - start.x, y: end.y - start.y)
                }
            }

            routedEdges.append(RoutedGraphEdge(
                edgeIndex: edgeIdx,
                from: edge.from,
                to: edge.to,
                label: edge.label,
                wrappedLabel: nil,
                style: edge.style,
                hasArrow: edge.hasArrow,
                segments: segments,
                endPoint: endPoint,
                endTangent: endTangent,
                labelPoint: nil,
                pillRect: nil
            ))
        }

        // 3. Collision-aware edge label pill placement (avoiding all nodes and previously placed pills).
        let pillFont = MermaidTypography.ctFont(size: 10, weight: .medium, family: textStyle.fontFamily, textStyle: textStyle)
        let pillLineHeight = MermaidTypography.lineHeight(for: pillFont, extra: 2)
        var placedPillRects: [CGRect] = []
        let nodeObstacles = nodes.map { $0.frame.insetBy(dx: -4, dy: -4) }

        let pillMaxWidth = resolvedEdgePillMaxWidth(availableWidth: availableWidth)
        for idx in routedEdges.indices {
            guard let rawLabel = routedEdges[idx].label, !rawLabel.isEmpty else { continue }
            let lines = wrapText(rawLabel, font: pillFont, maxWidth: pillMaxWidth)
            let wrapped = lines.joined(separator: "\n")
            var maxLineW: CGFloat = 0
            for line in lines {
                maxLineW = max(maxLineW, MermaidTypography.measureLineWidth(line, font: pillFont))
            }
            let pillSize = CGSize(
                width: ceil(maxLineW) + 14,
                height: max(pillLineHeight, CGFloat(lines.count) * pillLineHeight) + 6
            )

            let segs = routedEdges[idx].segments
            let tCandidates: [CGFloat] = [0.5, 0.62, 0.38, 0.72, 0.28, 0.80, 0.20]
            let nudgeSteps: [CGFloat] = [0, -18, 18, -36, 36, -54, 54]

            var bestPoint = evaluateSegments(segs, at: 0.5)
            var bestRect = CGRect(
                x: bestPoint.x - pillSize.width * 0.5,
                y: bestPoint.y - pillSize.height * 0.5,
                width: pillSize.width,
                height: pillSize.height
            )
            var bestPenalty = CGFloat.greatestFiniteMagnitude

            searchLoop: for nudge in nudgeSteps {
                for u in tCandidates {
                    let basePt = evaluateSegments(segs, at: u)
                    let pt = direction.isHorizontal
                        ? CGPoint(x: basePt.x, y: basePt.y + nudge)
                        : CGPoint(x: basePt.x + nudge, y: basePt.y)
                    let rect = CGRect(
                        x: pt.x - pillSize.width * 0.5,
                        y: pt.y - pillSize.height * 0.5,
                        width: pillSize.width,
                        height: pillSize.height
                    )
                    let paddedRect = rect.insetBy(dx: -3, dy: -3)

                    var penalty: CGFloat = abs(u - 0.5) * 4 + abs(nudge) * 0.2
                    var collides = false
                    for obs in nodeObstacles where paddedRect.intersects(obs) {
                        collides = true
                        let inter = paddedRect.intersection(obs)
                        penalty += inter.width * inter.height * 10
                    }
                    for other in placedPillRects where paddedRect.intersects(other) {
                        collides = true
                        let inter = paddedRect.intersection(other)
                        penalty += inter.width * inter.height * 10
                    }

                    if !collides {
                        bestPoint = pt
                        bestRect = rect
                        bestPenalty = 0
                        break searchLoop
                    }
                    if penalty < bestPenalty {
                        bestPenalty = penalty
                        bestPoint = pt
                        bestRect = rect
                    }
                }
            }

            routedEdges[idx].wrappedLabel = wrapped
            routedEdges[idx].labelPoint = bestPoint
            routedEdges[idx].pillRect = bestRect
            placedPillRects.append(bestRect)
        }

        // 4. Normalize canvas bounds across nodes, subgraphs, routed curves, and edge pills.
        var contentBounds: CGRect? = nil
        func includeRect(_ r: CGRect) {
            contentBounds = contentBounds.map { $0.union(r) } ?? r
        }
        func includePoint(_ p: CGPoint) {
            includeRect(CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
        }

        for node in nodes {
            includeRect(node.frame)
        }
        for sg in subgraphs where !sg.frame.isEmpty {
            includeRect(sg.frame)
        }
        for edge in routedEdges {
            for seg in edge.segments {
                for step in 0...6 {
                    includePoint(evalCubic(seg.start, seg.c1, seg.c2, seg.end, t: CGFloat(step) / 6.0))
                }
            }
            if let pill = edge.pillRect {
                includeRect(pill)
            }
        }

        let canvasMargin: CGFloat = 20
        if let bounds = contentBounds {
            let dx = canvasMargin - bounds.minX
            let dy = canvasMargin - bounds.minY
            if abs(dx) > 0.01 || abs(dy) > 0.01 {
                for i in nodes.indices {
                    nodes[i].frame = nodes[i].frame.offsetBy(dx: dx, dy: dy)
                }
                for i in subgraphs.indices where !subgraphs[i].frame.isEmpty {
                    subgraphs[i].frame = subgraphs[i].frame.offsetBy(dx: dx, dy: dy)
                }
                for i in routedEdges.indices {
                    for s in routedEdges[i].segments.indices {
                        routedEdges[i].segments[s].start.x += dx
                        routedEdges[i].segments[s].start.y += dy
                        routedEdges[i].segments[s].c1.x += dx
                        routedEdges[i].segments[s].c1.y += dy
                        routedEdges[i].segments[s].c2.x += dx
                        routedEdges[i].segments[s].c2.y += dy
                        routedEdges[i].segments[s].end.x += dx
                        routedEdges[i].segments[s].end.y += dy
                    }
                    routedEdges[i].endPoint.x += dx
                    routedEdges[i].endPoint.y += dy
                    if let lp = routedEdges[i].labelPoint {
                        routedEdges[i].labelPoint = CGPoint(x: lp.x + dx, y: lp.y + dy)
                    }
                    if let pr = routedEdges[i].pillRect {
                        routedEdges[i].pillRect = pr.offsetBy(dx: dx, dy: dy)
                    }
                }
            }
            let totalW = bounds.width + canvasMargin * 2
            let totalH = bounds.height + canvasMargin * 2
            return GraphLayoutResult(
                nodes: nodes,
                nodeIndex: nodeIndex,
                edges: edges,
                routedEdges: routedEdges,
                subgraphs: subgraphs,
                canvasSize: CGSize(width: max(220, ceil(totalW)), height: max(120, ceil(totalH))),
                direction: direction
            )
        }

        return GraphLayoutResult(
            nodes: nodes,
            nodeIndex: nodeIndex,
            edges: edges,
            routedEdges: routedEdges,
            subgraphs: subgraphs,
            canvasSize: CGSize(width: 220, height: 120),
            direction: direction
        )
    }

    private static func evalCubic(_ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p3: CGPoint, t: CGFloat) -> CGPoint {
        let mt = 1 - t
        let mt2 = mt * mt
        let t2 = t * t
        return CGPoint(
            x: mt2 * mt * p0.x + 3 * mt2 * t * c1.x + 3 * mt * t2 * c2.x + t2 * t * p3.x,
            y: mt2 * mt * p0.y + 3 * mt2 * t * c1.y + 3 * mt * t2 * c2.y + t2 * t * p3.y
        )
    }

    private static func evaluateSegments(_ segments: [GraphCubicSegment], at u: CGFloat) -> CGPoint {
        guard !segments.isEmpty else { return .zero }
        if segments.count == 1 {
            let s = segments[0]
            return evalCubic(s.start, s.c1, s.c2, s.end, t: u)
        }
        let clamped = max(0, min(1, u))
        let scaled = clamped * CGFloat(segments.count)
        let idx = min(segments.count - 1, Int(scaled))
        let localT = scaled - CGFloat(idx)
        let s = segments[idx]
        return evalCubic(s.start, s.c1, s.c2, s.end, t: localT)
    }

    private static func segmentIntersectsRect(_ p0: CGPoint, _ p1: CGPoint, _ rect: CGRect) -> Bool {
        if rect.contains(p0) || rect.contains(p1) { return true }
        let dx = p1.x - p0.x
        let dy = p1.y - p0.y
        var tMin: CGFloat = 0
        var tMax: CGFloat = 1
        let checks: [(CGFloat, CGFloat)] = [
            (-dx, p0.x - rect.minX),
            (dx, rect.maxX - p0.x),
            (-dy, p0.y - rect.minY),
            (dy, rect.maxY - p0.y),
        ]
        for (p, q) in checks {
            if abs(p) < 1e-6 {
                if q < 0 { return false }
            } else {
                let r = q / p
                if p < 0 {
                    if r > tMax { return false }
                    if r > tMin { tMin = r }
                } else {
                    if r < tMin { return false }
                    if r < tMax { tMax = r }
                }
            }
        }
        return tMin <= tMax
    }

    private static func positionMap(_ layer: [Int]) -> [Int: Double] {
        var map: [Int: Double] = [:]
        for (pos, nodeIdx) in layer.enumerated() {
            map[nodeIdx] = Double(pos)
        }
        return map
    }

    private static func barycenter(
        for node: Int,
        neighbors: [Int],
        positions: [Int: Double],
        fallback: Int
    ) -> Double {
        let vals = neighbors.compactMap { positions[$0] }
        guard !vals.isEmpty else { return Double(fallback) * 0.01 }
        return vals.reduce(0, +) / Double(vals.count)
    }
}

// MARK: - SwiftUI Mermaid Diagram View

struct MermaidDiagramView: View {
    let diagram: MermaidDiagram
    var zoomScale: CGFloat = 1.0
    var fontFamily: String? = nil
    var textStyle: MermaidTextStyle = .default
    var availableWidth: CGFloat? = nil

    private var effectiveTextStyle: MermaidTextStyle {
        textStyle.merged(fontFamily: fontFamily)
    }

    @ViewBuilder
    var body: some View {
        let style = effectiveTextStyle
        if let graphLayout = Self.graphLayout(for: diagram, fontFamily: style.fontFamily, textStyle: style, availableWidth: availableWidth) {
            MermaidGraphCanvasView(layout: graphLayout, zoomScale: zoomScale, fontFamily: style.fontFamily, textStyle: style)
        } else {
            switch diagram {
            case .sequence(let sequence):
                MermaidSequenceCanvasView(diagram: sequence, zoomScale: zoomScale, fontFamily: style.fontFamily, textStyle: style)
            case .pie(let pie):
                MermaidPieCanvasView(chart: pie, zoomScale: zoomScale, fontFamily: style.fontFamily, textStyle: style)
            case .flowchart, .state, .classDiagram, .erDiagram:
                EmptyView()
            }
        }
    }

    private nonisolated static func normalizedAvailableWidth(_ availableWidth: CGFloat?) -> CGFloat? {
        guard let availableWidth, availableWidth.isFinite, availableWidth > 1 else { return nil }
        return CGFloat(max(16, Int((availableWidth / 16).rounded()) * 16))
    }

    fileprivate nonisolated static func graphLayout(
        for diagram: MermaidDiagram,
        fontFamily: String? = nil,
        textStyle: MermaidTextStyle = .default,
        availableWidth: CGFloat? = nil
    ) -> GraphLayoutResult? {
        let style = textStyle.merged(fontFamily: fontFamily)
        let normWidth = normalizedAvailableWidth(availableWidth)
        let bucket = normWidth.map { Int($0) } ?? 0
        switch diagram {
        case .flowchart(let flowchart):
            return MermaidRenderCache.shared.graphLayout(for: diagram, textStyle: style, widthBucket: bucket) {
                var result = MermaidGraphLayoutEngine.layoutFlowchart(flowchart, fontSize: 12, fontFamily: style.fontFamily, textStyle: style, availableWidth: normWidth)
                result.selectableLabels = MermaidGraphCanvasView.selectableLabels(for: result, fontFamily: style.fontFamily, textStyle: style)
                return result
            }
        case .state(let stateDiagram):
            return MermaidRenderCache.shared.graphLayout(for: diagram, textStyle: style, widthBucket: bucket) {
                var result = MermaidGraphLayoutEngine.layoutFlowchart(stateDiagram.flowchart, fontSize: 12, fontFamily: style.fontFamily, textStyle: style, availableWidth: normWidth)
                result.selectableLabels = MermaidGraphCanvasView.selectableLabels(for: result, fontFamily: style.fontFamily, textStyle: style)
                return result
            }
        case .classDiagram(let classDiagram):
            return MermaidRenderCache.shared.graphLayout(for: diagram, textStyle: style, widthBucket: bucket) {
                var result = MermaidGraphLayoutEngine.layoutClassDiagram(classDiagram, fontSize: 11.5, fontFamily: style.fontFamily, textStyle: style, availableWidth: normWidth)
                result.selectableLabels = MermaidGraphCanvasView.selectableLabels(for: result, fontFamily: style.fontFamily, textStyle: style)
                return result
            }
        case .erDiagram(let erDiagram):
            return MermaidRenderCache.shared.graphLayout(for: diagram, textStyle: style, widthBucket: bucket) {
                var result = MermaidGraphLayoutEngine.layoutERDiagram(erDiagram, fontSize: 11.5, fontFamily: style.fontFamily, textStyle: style, availableWidth: normWidth)
                result.selectableLabels = MermaidGraphCanvasView.selectableLabels(for: result, fontFamily: style.fontFamily, textStyle: style)
                return result
            }
        case .sequence, .pie:
            return nil
        }
    }

    nonisolated static func preferredContentSize(
        for diagram: MermaidDiagram,
        zoomScale: CGFloat = 1.0,
        fontFamily: String? = nil,
        textStyle: MermaidTextStyle = .default,
        availableWidth: CGFloat? = nil
    ) -> CGSize {
        let style = textStyle.merged(fontFamily: fontFamily)
        if let graphLayout = graphLayout(for: diagram, fontFamily: style.fontFamily, textStyle: style, availableWidth: availableWidth) {
            let safeZoom = MermaidSafetyLimits.clampedZoom(for: graphLayout.canvasSize, requestedZoom: zoomScale)
            return CGSize(
                width: ceil(graphLayout.canvasSize.width * safeZoom),
                height: ceil(graphLayout.canvasSize.height * safeZoom)
            )
        }
        switch diagram {
        case .sequence(let sequence):
            let computed = MermaidRenderCache.shared.sequenceLayout(for: sequence, textStyle: style) {
                MermaidSequenceCanvasView.computeLayout(for: sequence, fontFamily: style.fontFamily, textStyle: style)
            }
            let safeZoom = MermaidSafetyLimits.clampedZoom(for: computed.size, requestedZoom: zoomScale)
            return CGSize(
                width: ceil(computed.size.width * safeZoom),
                height: ceil(computed.size.height * safeZoom)
            )
        case .pie(let pie):
            return MermaidPieCanvasView.preferredSize(for: pie, zoomScale: zoomScale, fontFamily: style.fontFamily, textStyle: style)
        case .flowchart, .state, .classDiagram, .erDiagram:
            return .zero
        }
    }

    /// Converts overflowing horizontal flowcharts/state diagrams (`LR`/`RL`) into vertical (`TD`/`BT`)
    /// so inline diagrams fit constrained chat widths cleanly instead of clipping horizontally.
    /// During an open streaming fence (`allowOrientationFlip == false`), orientation stays locked to avoid mid-stream jumps.
    nonisolated static func responsiveDiagram(
        for diagram: MermaidDiagram,
        availableWidth: CGFloat?,
        textStyle: MermaidTextStyle = .default,
        allowOrientationFlip: Bool = true
    ) -> MermaidDiagram {
        guard allowOrientationFlip, let availableWidth, availableWidth > 60 else { return diagram }
        switch diagram {
        case .flowchart(var fc) where fc.direction.isHorizontal:
            let naturalWidth = preferredContentSize(
                for: diagram,
                zoomScale: 1.0,
                textStyle: textStyle,
                availableWidth: availableWidth
            ).width
            if naturalWidth + 24 > availableWidth {
                fc.direction = (fc.direction == .rl) ? .bt : .td
                return .flowchart(fc)
            }
            return diagram
        case .state(var sd) where sd.flowchart.direction.isHorizontal:
            let naturalWidth = preferredContentSize(
                for: diagram,
                zoomScale: 1.0,
                textStyle: textStyle,
                availableWidth: availableWidth
            ).width
            if naturalWidth + 24 > availableWidth {
                sd.flowchart.direction = (sd.flowchart.direction == .rl) ? .bt : .td
                return .state(sd)
            }
            return diagram
        default:
            return diagram
        }
    }

    /// Computes the 68% viewport height cap clamped to `280...680pt`.
    nonisolated static func clampedInlineMaxHeight(forViewportHeight viewportHeight: CGFloat) -> CGFloat {
        let validHeight = (viewportHeight.isFinite && viewportHeight > 1) ? viewportHeight : 600
        return min(680, max(280, validHeight * 0.68))
    }

    @MainActor
    static func resolvedInlineMaxHeight(viewportHeight: CGFloat?) -> CGFloat {
        let resolved: CGFloat = {
            if let viewportHeight, viewportHeight.isFinite, viewportHeight > 1 {
                return viewportHeight
            }
            if let windowHeight = NSApp?.keyWindow?.contentView?.bounds.height,
               windowHeight.isFinite,
               windowHeight > 1 {
                return windowHeight
            }
            return 600
        }()
        return clampedInlineMaxHeight(forViewportHeight: resolved)
    }

    struct InlineFitLayout: Equatable, Sendable {
        let zoomScale: CGFloat
        let scaledContentSize: CGSize
        let needsHorizontalScroll: Bool
        let needsVerticalScroll: Bool
    }

    /// Proportionally scales down diagrams taller than `maxHeight` so inline Mermaid blocks never blow out the timeline.
    nonisolated static func inlineFitZoomScale(for contentSize: CGSize, maxHeight: CGFloat) -> CGFloat {
        guard contentSize.height.isFinite,
              contentSize.height > maxHeight,
              maxHeight > 1 else {
            return 1.0
        }
        return max(0.1, min(1.0, maxHeight / contentSize.height))
    }

    /// Resolves inline Mermaid zoom scale and scroll axis eligibility while accounting for outer container padding,
    /// preventing 1-20pt rounding/padding mismatches from spawning redundant scrollbars when the full diagram fits.
    nonisolated static func resolvedInlineFitLayout(
        for diagram: MermaidDiagram,
        naturalSize: CGSize,
        maxInlineHeight: CGFloat,
        innerViewportWidth: CGFloat,
        outerPadding: CGFloat = 10,
        textStyle: MermaidTextStyle = .default,
        availableWidth: CGFloat? = nil
    ) -> InlineFitLayout {
        let safePadding = max(0, outerPadding)
        let verticalPaddingTotal = safePadding * 2
        let maxContentHeight = max(80, maxInlineHeight - verticalPaddingTotal)
        var scale = inlineFitZoomScale(for: naturalSize, maxHeight: maxContentHeight)
        var measured = scale >= 0.999
            ? naturalSize
            : preferredContentSize(
                for: diagram,
                zoomScale: scale,
                textStyle: textStyle,
                availableWidth: availableWidth
            )
        // Secondary calibration handles diagrams whose clampedZoom or minimum font floors caused
        // the first proportional estimate to still exceed `maxContentHeight`.
        if measured.height > maxContentHeight + 1.0, scale > 0.1 {
            let calibrated = max(0.1, min(scale, scale * (maxContentHeight / measured.height)))
            if abs(calibrated - scale) > 0.001 {
                scale = calibrated
                measured = preferredContentSize(
                    for: diagram,
                    zoomScale: scale,
                    textStyle: textStyle,
                    availableWidth: availableWidth
                )
            }
        }
        // Guard against minor `ceil(...)` overshoot when scaled right onto the height budget.
        if measured.height > maxContentHeight, measured.height <= maxContentHeight + 2.0, scale > 0.1 {
            let nudged = max(0.1, scale * ((maxContentHeight - 1.0) / measured.height))
            if abs(nudged - scale) > 0.0005 {
                let remeasured = preferredContentSize(
                    for: diagram,
                    zoomScale: nudged,
                    textStyle: textStyle,
                    availableWidth: availableWidth
                )
                if remeasured.height <= maxContentHeight {
                    scale = nudged
                    measured = remeasured
                }
            }
        }
        let needsH = innerViewportWidth > 1 && measured.width > innerViewportWidth + 1.5
        let needsV = (measured.height + verticalPaddingTotal) > maxInlineHeight + 2.0
        return InlineFitLayout(
            zoomScale: scale,
            scaledContentSize: measured,
            needsHorizontalScroll: needsH,
            needsVerticalScroll: needsV
        )
    }
}

/// Pure, testable streaming Mermaid stabilizer: trims half-written trailing lines while open,
/// throttles incremental re-parses to ~250ms, and preserves the last valid diagram on transient syntax errors.
struct MermaidStreamingStabilizer: Sendable {
    struct UpdateResult: Sendable {
        let diagram: MermaidDiagram?
        let status: MermaidParseStatus
        let deferredRefreshDelay: TimeInterval?
    }

    let throttleInterval: TimeInterval
    private(set) var cachedDiagram: MermaidDiagram?
    private(set) var lastStatus: MermaidParseStatus = .incomplete
    private(set) var lastInspectedSource: String?
    private(set) var lastParseTimestamp: TimeInterval?
    private(set) var lastRawCode: String?

    init(throttleInterval: TimeInterval = 0.25) {
        self.throttleInterval = max(0, throttleInterval)
    }

    mutating func evaluate(
        code: String,
        isOpenFence: Bool,
        isStreaming: Bool,
        now: TimeInterval
    ) -> UpdateResult {
        let candidateSource = MermaidDiagramParser.streamingInspectSource(for: code, isOpenFence: isOpenFence)
        // If this block slot was cleared (`code.isEmpty`) or reused for an unrelated chart whose
        // trimmed candidate no longer continues the last inspected valid prefix (and raw code isn't
        // a direct prefix continuation), immediately drop cached state so stale diagrams never leak.
        let isReplacement: Bool = {
            if code.isEmpty {
                return cachedDiagram != nil || lastInspectedSource != nil
            }
            if let prevInspected = lastInspectedSource, !prevInspected.isEmpty {
                let continuesInspected = candidateSource.hasPrefix(prevInspected) || code.hasPrefix(prevInspected)
                let continuesRaw = lastRawCode.map { !$0.isEmpty && code.hasPrefix($0) } ?? false
                return !continuesInspected && !continuesRaw
            }
            if let prevRaw = lastRawCode, !prevRaw.isEmpty {
                return !code.hasPrefix(prevRaw)
            }
            return false
        }()
        if isReplacement {
            cachedDiagram = nil
            lastStatus = .incomplete
            lastInspectedSource = nil
            lastParseTimestamp = nil
        }
        lastRawCode = code

        if !isOpenFence {
            if candidateSource == lastInspectedSource && (cachedDiagram != nil || !isStreaming) {
                return UpdateResult(
                    diagram: cachedDiagram,
                    status: cachedDiagram.map { .parsed($0) } ?? lastStatus,
                    deferredRefreshDelay: nil
                )
            }
            let status = MermaidDiagramParser.inspect(candidateSource)
            lastInspectedSource = candidateSource
            lastParseTimestamp = now
            if case let .parsed(diagram) = status {
                cachedDiagram = diagram
                lastStatus = status
                return UpdateResult(diagram: diagram, status: status, deferredRefreshDelay: nil)
            }
            lastStatus = status
            if let cached = cachedDiagram {
                return UpdateResult(diagram: cached, status: .parsed(cached), deferredRefreshDelay: nil)
            }
            return UpdateResult(diagram: nil, status: status, deferredRefreshDelay: nil)
        }

        if candidateSource.isEmpty {
            if let cached = cachedDiagram {
                return UpdateResult(diagram: cached, status: .parsed(cached), deferredRefreshDelay: nil)
            }
            lastStatus = .incomplete
            return UpdateResult(diagram: nil, status: .incomplete, deferredRefreshDelay: nil)
        }

        if candidateSource == lastInspectedSource {
            return UpdateResult(
                diagram: cachedDiagram,
                status: cachedDiagram.map { .parsed($0) } ?? lastStatus,
                deferredRefreshDelay: nil
            )
        }

        if let cached = cachedDiagram,
           let lastTime = lastParseTimestamp,
           (now - lastTime) < throttleInterval {
            let remaining = max(0.01, throttleInterval - (now - lastTime))
            return UpdateResult(diagram: cached, status: .parsed(cached), deferredRefreshDelay: remaining)
        }

        let status = MermaidDiagramParser.inspect(candidateSource)
        lastInspectedSource = candidateSource
        lastParseTimestamp = now
        if case let .parsed(diagram) = status {
            cachedDiagram = diagram
            lastStatus = status
            return UpdateResult(diagram: diagram, status: status, deferredRefreshDelay: nil)
        }
        lastStatus = status
        if let cached = cachedDiagram {
            return UpdateResult(diagram: cached, status: .parsed(cached), deferredRefreshDelay: nil)
        }
        return UpdateResult(diagram: nil, status: status, deferredRefreshDelay: nil)
    }
}

// MARK: - Flowchart / State / Class / ER Canvas

private struct MermaidGraphCanvasView: View {
    let layout: GraphLayoutResult
    let zoomScale: CGFloat
    var fontFamily: String? = nil
    var textStyle: MermaidTextStyle = .default

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator

    var body: some View {
        let effectiveZoom = MermaidSafetyLimits.clampedZoom(for: layout.canvasSize, requestedZoom: zoomScale)
        let scaledSize = CGSize(
            width: ceil(layout.canvasSize.width * effectiveZoom),
            height: ceil(layout.canvasSize.height * effectiveZoom)
        )

        Canvas { context, _ in
            _ = colorScheme
            context.scaleBy(x: effectiveZoom, y: effectiveZoom)

            // 1. Subgraph containers
            let subgraphTitleFont = MermaidTypography.font(size: 10.5, weight: .semibold, family: fontFamily, textStyle: textStyle)
            for sg in layout.subgraphs where !sg.frame.isEmpty {
                let sgPath = Path(roundedRect: sg.frame, cornerRadius: 9)
                context.fill(sgPath, with: .color(Color.difChip.opacity(0.38)))
                context.stroke(
                    sgPath,
                    with: .color(Color.difAccent.opacity(0.45)),
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                )
                let titleText = Text(sg.title)
                    .font(subgraphTitleFont)
                    .foregroundStyle(Color.difText2)
                context.draw(
                    titleText,
                    at: CGPoint(x: sg.frame.minX + 10, y: sg.frame.minY + 13),
                    anchor: .leading
                )
            }

            // 2. Edges & Arrowheads
            for routed in layout.routedEdges {
                guard let firstSeg = routed.segments.first else { continue }
                var path = Path()
                path.move(to: firstSeg.start)
                for seg in routed.segments {
                    path.addCurve(to: seg.end, control1: seg.c1, control2: seg.c2)
                }

                let lineWidth: CGFloat = routed.style == .thick ? 2.4 : 1.35
                let strokeStyle = routed.style == .dashed
                    ? StrokeStyle(lineWidth: lineWidth, lineCap: .round, dash: [5, 4])
                    : StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                let strokeColor = routed.style == .thick ? Color.difAccent.opacity(0.85) : Color.difText2.opacity(0.72)

                context.stroke(path, with: .color(strokeColor), style: strokeStyle)

                if routed.hasArrow {
                    drawArrowhead(
                        in: &context,
                        tip: routed.endPoint,
                        fromTangent: routed.endTangent,
                        color: strokeColor
                    )
                }
            }

            // 3. Edge Label Pills (drawn above lines, collision-resolved during layout)
            let pillCTFont = MermaidTypography.ctFont(size: 10, weight: .medium, family: fontFamily, textStyle: textStyle)
            let pillFont = MermaidTypography.font(size: 10, weight: .medium, family: fontFamily, textStyle: textStyle)
            let pillLineHeight = MermaidTypography.lineHeight(for: pillCTFont, extra: 2)
            for routed in layout.routedEdges {
                guard let label = routed.wrappedLabel ?? routed.label,
                      !label.isEmpty,
                      let point = routed.labelPoint,
                      let pillRect = routed.pillRect else { continue }
                let pillPath = Path(roundedRect: pillRect, cornerRadius: 5)
                context.fill(pillPath, with: .color(Color.difPanel))
                context.stroke(pillPath, with: .color(Color.difHairline), lineWidth: 0.85)
                let lines = label.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                if lines.count <= 1 {
                    let text = Text(label)
                        .font(pillFont)
                        .foregroundStyle(Color.difText)
                    context.draw(context.resolve(text), at: point, anchor: .center)
                } else {
                    let totalH = CGFloat(lines.count) * pillLineHeight
                    let firstCenterY = point.y - totalH * 0.5 + pillLineHeight * 0.5
                    for (lineIdx, line) in lines.enumerated() {
                        let lineText = Text(line)
                            .font(pillFont)
                            .foregroundStyle(Color.difText)
                        context.draw(
                            context.resolve(lineText),
                            at: CGPoint(x: point.x, y: firstCenterY + CGFloat(lineIdx) * pillLineHeight),
                            anchor: .center
                        )
                    }
                }
            }

            // 4. Nodes
            for node in layout.nodes {
                drawNode(node, in: &context)
            }
        }
        .frame(width: scaledSize.width, height: scaledSize.height)
        .overlay {
            if !isSnapshotRender {
                let labels = layout.selectableLabels.isEmpty
                    ? Self.selectableLabels(for: layout, fontFamily: fontFamily, textStyle: textStyle)
                    : layout.selectableLabels
                if !labels.isEmpty {
                    MermaidTextSelectionOverlay(
                        labels: labels,
                        zoomScale: effectiveZoom,
                        canvasSize: scaledSize,
                        fontFamily: fontFamily,
                        textStyle: textStyle,
                        selectionCoordinator: selectionCoordinator
                    )
                }
            }
        }
    }

    fileprivate nonisolated static func selectableLabels(
        for layout: GraphLayoutResult,
        fontFamily: String?,
        textStyle: MermaidTextStyle
    ) -> [MermaidSelectableLabel] {
        var items: [MermaidSelectableLabel] = []

        for sg in layout.subgraphs where !sg.frame.isEmpty && !sg.title.isEmpty {
            items.append(MermaidSelectableLabel.measured(
                text: sg.title,
                anchorPoint: CGPoint(x: sg.frame.minX + 10, y: sg.frame.minY + 13),
                anchor: .leading,
                fontSize: 10.5,
                weight: .semibold,
                design: .default,
                alignment: .left,
                explicitLineHeight: nil,
                fontFamily: fontFamily,
                textStyle: textStyle
            ))
        }

        let pillCTFont = MermaidTypography.ctFont(size: 10, weight: .medium, family: fontFamily, textStyle: textStyle)
        let pillLineHeight = MermaidTypography.lineHeight(for: pillCTFont, extra: 2)
        for routed in layout.routedEdges {
            guard let label = routed.wrappedLabel ?? routed.label,
                  !label.isEmpty,
                  let point = routed.labelPoint,
                  routed.pillRect != nil else { continue }
            let lines = label.split(separator: "\n", omittingEmptySubsequences: false)
            items.append(MermaidSelectableLabel.measured(
                text: label,
                anchorPoint: point,
                anchor: .center,
                fontSize: 10,
                weight: .medium,
                design: .default,
                alignment: .center,
                explicitLineHeight: lines.count > 1 ? pillLineHeight : nil,
                fontFamily: fontFamily,
                textStyle: textStyle
            ))
        }

        let effective = textStyle.merged(fontFamily: fontFamily)
        let bodyDesign: Font.Design = effective.fontFamily == nil ? .monospaced : .default
        for node in layout.nodes where !node.isStartTerminal && !node.isEndTerminal {
            if node.subtitleLines.isEmpty && node.compartmentHeaderHeight <= 0 {
                let wrapped = (node.wrappedTitleLines.isEmpty ? [node.title] : node.wrappedTitleLines).joined(separator: "\n")
                guard !wrapped.isEmpty else { continue }
                let centerY = node.shape == .database ? node.frame.midY + 4 : node.frame.midY
                items.append(MermaidSelectableLabel.measured(
                    text: wrapped,
                    anchorPoint: CGPoint(x: node.frame.midX, y: centerY),
                    anchor: .center,
                    fontSize: 12,
                    weight: .medium,
                    design: .default,
                    alignment: .left,
                    explicitLineHeight: nil,
                    fontFamily: fontFamily,
                    textStyle: textStyle
                ))
            } else {
                let titleLines = node.wrappedTitleLines.isEmpty
                    ? node.title.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                    : node.wrappedTitleLines
                let headerHeight = node.compartmentHeaderHeight > 0
                    ? min(node.frame.height, node.compartmentHeaderHeight)
                    : CGFloat(max(1, titleLines.count)) * 16 + 12
                let headerRect = CGRect(x: node.frame.minX, y: node.frame.minY, width: node.frame.width, height: headerHeight)
                let titleStr = titleLines.joined(separator: "\n")
                if !titleStr.isEmpty {
                    items.append(MermaidSelectableLabel.measured(
                        text: titleStr,
                        anchorPoint: CGPoint(x: headerRect.midX, y: headerRect.midY),
                        anchor: .center,
                        fontSize: 11.5,
                        weight: .semibold,
                        design: .default,
                        alignment: .left,
                        explicitLineHeight: nil,
                        fontFamily: fontFamily,
                        textStyle: textStyle
                    ))
                }
                let bodyLines = node.wrappedSubtitleLines.isEmpty ? node.subtitleLines : node.wrappedSubtitleLines
                let bodyStr = bodyLines.joined(separator: "\n")
                if !bodyStr.isEmpty {
                    items.append(MermaidSelectableLabel.measured(
                        text: bodyStr,
                        anchorPoint: CGPoint(x: node.frame.minX + 9, y: headerRect.maxY + 6),
                        anchor: .topLeading,
                        fontSize: 10,
                        weight: .regular,
                        design: bodyDesign,
                        alignment: .left,
                        explicitLineHeight: nil,
                        fontFamily: fontFamily,
                        textStyle: textStyle
                    ))
                }
            }
        }

        return items
    }

    private func drawNode(_ node: GraphBoxNode, in context: inout GraphicsContext) {
        if node.isStartTerminal {
            let circle = Path(ellipseIn: node.frame)
            context.fill(circle, with: .color(Color.difAccent))
            return
        }
        if node.isEndTerminal {
            let outer = Path(ellipseIn: node.frame)
            context.stroke(outer, with: .color(Color.difAccent), lineWidth: 1.8)
            let inner = Path(ellipseIn: node.frame.insetBy(dx: 5, dy: 5))
            context.fill(inner, with: .color(Color.difAccent))
            return
        }

        let fillColor = Color.difPanel
        let borderColor = node.shape == .diamond ? Color.difAccent.opacity(0.75) : Color.difHairline

        switch node.shape {
        case .rect:
            let path = Path(roundedRect: node.frame, cornerRadius: 4)
            context.fill(path, with: .color(fillColor))
            context.stroke(path, with: .color(borderColor), lineWidth: 1.1)

        case .rounded:
            let path = Path(roundedRect: node.frame, cornerRadius: 10)
            context.fill(path, with: .color(fillColor))
            context.stroke(path, with: .color(borderColor), lineWidth: 1.1)

        case .stadium:
            let radius = node.frame.height * 0.5
            let path = Path(roundedRect: node.frame, cornerRadius: radius)
            context.fill(path, with: .color(fillColor))
            context.stroke(path, with: .color(borderColor), lineWidth: 1.1)

        case .circle:
            let path = Path(ellipseIn: node.frame)
            context.fill(path, with: .color(fillColor))
            context.stroke(path, with: .color(borderColor), lineWidth: 1.1)

        case .diamond:
            let f = node.frame
            var path = Path()
            path.move(to: CGPoint(x: f.midX, y: f.minY))
            path.addLine(to: CGPoint(x: f.maxX, y: f.midY))
            path.addLine(to: CGPoint(x: f.midX, y: f.maxY))
            path.addLine(to: CGPoint(x: f.minX, y: f.midY))
            path.closeSubpath()
            context.fill(path, with: .color(Color.difChip.opacity(0.65)))
            context.stroke(path, with: .color(borderColor), lineWidth: 1.2)

        case .database:
            let f = node.frame
            let ellipseH: CGFloat = 10
            var body = Path()
            body.move(to: CGPoint(x: f.minX, y: f.minY + ellipseH * 0.5))
            body.addLine(to: CGPoint(x: f.minX, y: f.maxY - ellipseH * 0.5))
            body.addCurve(
                to: CGPoint(x: f.maxX, y: f.maxY - ellipseH * 0.5),
                control1: CGPoint(x: f.minX, y: f.maxY + 2),
                control2: CGPoint(x: f.maxX, y: f.maxY + 2)
            )
            body.addLine(to: CGPoint(x: f.maxX, y: f.minY + ellipseH * 0.5))
            body.closeSubpath()
            context.fill(body, with: .color(fillColor))
            context.stroke(body, with: .color(borderColor), lineWidth: 1.1)

            let cap = Path(ellipseIn: CGRect(x: f.minX, y: f.minY, width: f.width, height: ellipseH))
            context.fill(cap, with: .color(Color.difChip))
            context.stroke(cap, with: .color(borderColor), lineWidth: 1.1)
        }

        if node.subtitleLines.isEmpty && node.compartmentHeaderHeight <= 0 {
            let wrapped = (node.wrappedTitleLines.isEmpty ? [node.title] : node.wrappedTitleLines).joined(separator: "\n")
            let text = Text(wrapped)
                .font(MermaidTypography.font(size: 12, weight: .medium, family: fontFamily, textStyle: textStyle))
                .foregroundStyle(Color.difText)
            let centerY = node.shape == .database ? node.frame.midY + 4 : node.frame.midY
            context.draw(text, at: CGPoint(x: node.frame.midX, y: centerY), anchor: .center)
        } else {
            // Class / ER compartment node using exact layout-computed header height and pre-wrapped lines.
            let titleLines = node.wrappedTitleLines.isEmpty
                ? node.title.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                : node.wrappedTitleLines
            let headerHeight = node.compartmentHeaderHeight > 0
                ? min(node.frame.height, node.compartmentHeaderHeight)
                : CGFloat(max(1, titleLines.count)) * 16 + 12
            let headerRect = CGRect(x: node.frame.minX, y: node.frame.minY, width: node.frame.width, height: headerHeight)
            let headerFill = Path(roundedRect: headerRect, cornerRadius: 4)
            context.fill(headerFill, with: .color(Color.difChip.opacity(0.65)))

            let titleText = Text(titleLines.joined(separator: "\n"))
                .font(MermaidTypography.font(size: 11.5, weight: .semibold, family: fontFamily, textStyle: textStyle))
                .foregroundStyle(Color.difText)
            context.draw(titleText, at: CGPoint(x: headerRect.midX, y: headerRect.midY), anchor: .center)

            let bodyLines = node.wrappedSubtitleLines.isEmpty ? node.subtitleLines : node.wrappedSubtitleLines
            if !bodyLines.isEmpty {
                var sep = Path()
                sep.move(to: CGPoint(x: node.frame.minX, y: headerRect.maxY))
                sep.addLine(to: CGPoint(x: node.frame.maxX, y: headerRect.maxY))
                context.stroke(sep, with: .color(Color.difHairline), lineWidth: 0.9)

                let bodyStr = bodyLines.joined(separator: "\n")
                let bodyText = Text(bodyStr)
                    .font(MermaidTypography.font(
                        size: 10,
                        weight: .regular,
                        design: textStyle.merged(fontFamily: fontFamily).fontFamily == nil ? .monospaced : .default,
                        family: fontFamily,
                        textStyle: textStyle
                    ))
                    .foregroundStyle(Color.difText2)
                context.draw(
                    bodyText,
                    at: CGPoint(x: node.frame.minX + 9, y: headerRect.maxY + 6),
                    anchor: .topLeading
                )
            }
        }
    }

    private func drawArrowhead(in context: inout GraphicsContext, tip: CGPoint, fromTangent: CGPoint, color: Color) {
        let len = hypot(fromTangent.x, fromTangent.y)
        guard len > 0.001 else { return }
        let ux = fromTangent.x / len
        let uy = fromTangent.y / len
        let arrowLen: CGFloat = 8.5
        let arrowHalfW: CGFloat = 4.2
        let base = CGPoint(x: tip.x - ux * arrowLen, y: tip.y - uy * arrowLen)
        let perpX = -uy * arrowHalfW
        let perpY = ux * arrowHalfW

        var head = Path()
        head.move(to: tip)
        head.addLine(to: CGPoint(x: base.x + perpX, y: base.y + perpY))
        head.addLine(to: CGPoint(x: base.x - perpX, y: base.y - perpY))
        head.closeSubpath()
        context.fill(head, with: .color(color))
    }
}

// MARK: - Sequence Diagram Canvas

private struct MermaidSequenceFlattenedRow: Sendable {
    enum Kind: Sendable {
        case message(number: Int?, fromIdx: Int, toIdx: Int, text: String, isDashed: Bool, hasArrow: Bool)
        case note(position: MermaidNotePosition, participantIndices: [Int], text: String, boxWidth: CGFloat)
    }
    var kind: Kind
    var y: CGFloat
    var height: CGFloat
}

private struct MermaidSequenceBlockFrame: Sendable {
    var kind: MermaidSequenceBlockKind
    var label: String
    var rect: CGRect
    var dividerYs: [(y: CGFloat, label: String?)]
}

private struct MermaidSequenceLayoutData: Sendable {
    var columnXs: [CGFloat]
    var columnWidths: [CGFloat]
    var wrappedParticipantTitles: [String]
    var headerBoxHeight: CGFloat
    var footerBoxHeight: CGFloat
    var headerTopY: CGFloat
    var headerBottomY: CGFloat
    var footerTopY: CGFloat
    var rows: [MermaidSequenceFlattenedRow]
    var blocks: [MermaidSequenceBlockFrame]
    var size: CGSize
    var selectableLabels: [MermaidSelectableLabel] = []
}

fileprivate struct MermaidSequenceCanvasView: View {
    let diagram: MermaidSequenceDiagram
    let zoomScale: CGFloat
    var fontFamily: String? = nil
    var textStyle: MermaidTextStyle = .default

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator
    fileprivate typealias FlattenedRow = MermaidSequenceFlattenedRow
    fileprivate typealias BlockFrame = MermaidSequenceBlockFrame

    var body: some View {
        let style = textStyle.merged(fontFamily: fontFamily)
        let computed = MermaidRenderCache.shared.sequenceLayout(for: diagram, textStyle: style) {
            Self.computeLayout(for: diagram, fontFamily: style.fontFamily, textStyle: style)
        }
        let effectiveZoom = MermaidSafetyLimits.clampedZoom(for: computed.size, requestedZoom: zoomScale)
        let scaledSize = CGSize(
            width: ceil(computed.size.width * effectiveZoom),
            height: ceil(computed.size.height * effectiveZoom)
        )

        Canvas { context, _ in
            _ = colorScheme
            context.scaleBy(x: effectiveZoom, y: effectiveZoom)

            // 1. Optional diagram title
            if let title = diagram.title, !title.isEmpty {
                let t = Text(title)
                    .font(MermaidTypography.font(size: 12.5, weight: .semibold, family: fontFamily, textStyle: style))
                    .foregroundStyle(Color.difText)
                context.draw(t, at: CGPoint(x: computed.size.width * 0.5, y: 16), anchor: .center)
            }

            // 2. Vertical lifelines
            for x in computed.columnXs {
                var lifeline = Path()
                lifeline.move(to: CGPoint(x: x, y: computed.headerBottomY))
                lifeline.addLine(to: CGPoint(x: x, y: computed.footerTopY))
                context.stroke(
                    lifeline,
                    with: .color(Color.difHairline),
                    style: StrokeStyle(lineWidth: 1.1, dash: [4, 4])
                )
            }

            // 3. Alt / Opt / Loop frames
            for block in computed.blocks {
                let path = Path(roundedRect: block.rect, cornerRadius: 6)
                context.fill(path, with: .color(Color.difChip.opacity(0.24)))
                context.stroke(path, with: .color(Color.difAccent.opacity(0.45)), lineWidth: 1.0)

                let badgeText = block.label.isEmpty ? block.kind.rawValue : "\(block.kind.rawValue) [\(block.label)]"
                let labelView = Text(badgeText)
                    .font(MermaidTypography.font(size: 10, weight: .semibold, family: fontFamily, textStyle: style))
                    .foregroundStyle(Color.difAccent)
                let resolved = context.resolve(labelView)
                let measured = resolved.measure(in: CGSize(width: block.rect.width - 16, height: 24))
                let tabRect = CGRect(x: block.rect.minX, y: block.rect.minY, width: measured.width + 14, height: 18)
                context.fill(Path(roundedRect: tabRect, cornerRadius: 4), with: .color(Color.difSelection.opacity(0.6)))
                context.draw(resolved, at: CGPoint(x: tabRect.minX + 7, y: tabRect.midY), anchor: .leading)

                for div in block.dividerYs {
                    var line = Path()
                    line.move(to: CGPoint(x: block.rect.minX, y: div.y))
                    line.addLine(to: CGPoint(x: block.rect.maxX, y: div.y))
                    context.stroke(
                        line,
                        with: .color(Color.difAccent.opacity(0.45)),
                        style: StrokeStyle(lineWidth: 0.9, dash: [4, 3])
                    )
                    if let divLabel = div.label, !divLabel.isEmpty {
                        let txt = Text("[\(divLabel)]")
                            .font(MermaidTypography.font(size: 10, weight: .medium, family: fontFamily, textStyle: style))
                            .foregroundStyle(Color.difText2)
                        context.draw(txt, at: CGPoint(x: block.rect.minX + 8, y: div.y + 10), anchor: .leading)
                    }
                }
            }

            // 4. Participant header & footer boxes
            for (idx, participant) in diagram.participants.enumerated() {
                let x = computed.columnXs[idx]
                let w = computed.columnWidths[idx]
                let wrappedTitle = idx < computed.wrappedParticipantTitles.count
                    ? computed.wrappedParticipantTitles[idx]
                    : (participant.isActor ? "◉ \(participant.alias)" : participant.alias)
                drawParticipantBox(
                    participant,
                    title: wrappedTitle,
                    rect: CGRect(x: x - w * 0.5, y: computed.headerTopY, width: w, height: computed.headerBoxHeight),
                    in: &context
                )
                drawParticipantBox(
                    participant,
                    title: wrappedTitle,
                    rect: CGRect(x: x - w * 0.5, y: computed.footerTopY, width: w, height: computed.footerBoxHeight),
                    in: &context
                )
            }

            // 5. Messages & Notes
            for row in computed.rows {
                switch row.kind {
                case let .message(number, fromIdx, toIdx, text, isDashed, hasArrow):
                    let x1 = computed.columnXs[fromIdx]
                    let x2 = computed.columnXs[toIdx]
                    let labelStr = number.map { "\($0). \(text)" } ?? text
                    let strokeColor = isDashed ? Color.difText2.opacity(0.8) : Color.difAccent
                    let strokeStyle = isDashed
                        ? StrokeStyle(lineWidth: 1.35, lineCap: .round, dash: [5, 4])
                        : StrokeStyle(lineWidth: 1.45, lineCap: .round)

                    if fromIdx == toIdx {
                        let midY = row.y + row.height * 0.5
                        let yTop = midY - 9
                        let yBot = midY + 9
                        var loop = Path()
                        loop.move(to: CGPoint(x: x1, y: yTop))
                        loop.addLine(to: CGPoint(x: x1 + 36, y: yTop))
                        loop.addLine(to: CGPoint(x: x1 + 36, y: yBot))
                        loop.addLine(to: CGPoint(x: x1, y: yBot))
                        context.stroke(loop, with: .color(strokeColor), style: strokeStyle)
                        if hasArrow {
                            drawHorizontalArrow(in: &context, tipX: x1, y: yBot, pointingRight: false, color: strokeColor)
                        }
                        if !labelStr.isEmpty {
                            drawSequenceText(
                                labelStr,
                                fontSize: 10.5,
                                weight: .medium,
                                color: .difText,
                                at: CGPoint(x: x1 + 42, y: midY),
                                anchor: .leading,
                                in: &context
                            )
                        }
                    } else {
                        let arrowY = row.y + row.height - 10
                        var line = Path()
                        line.move(to: CGPoint(x: x1, y: arrowY))
                        line.addLine(to: CGPoint(x: x2, y: arrowY))
                        context.stroke(line, with: .color(strokeColor), style: strokeStyle)
                        if hasArrow {
                            drawHorizontalArrow(in: &context, tipX: x2, y: arrowY, pointingRight: x2 > x1, color: strokeColor)
                        }
                        if !labelStr.isEmpty {
                            let midX = (x1 + x2) * 0.5
                            drawSequenceText(
                                labelStr,
                                fontSize: 11,
                                weight: .medium,
                                color: .difText,
                                at: CGPoint(x: midX, y: arrowY - 5),
                                anchor: .bottom,
                                in: &context
                            )
                        }
                    }

                case let .note(position, pIndices, text, boxW):
                    let xs = pIndices.map { computed.columnXs[$0] }
                    let minX = xs.min() ?? 60
                    let maxX = xs.max() ?? 60
                    let boxX: CGFloat
                    switch position {
                    case .over:
                        boxX = (minX + maxX) * 0.5 - boxW * 0.5
                    case .leftOf:
                        boxX = minX - boxW - 12
                    case .rightOf:
                        boxX = maxX + 12
                    }
                    let noteRect = CGRect(x: max(12, boxX), y: row.y + 4, width: boxW, height: row.height - 8)
                    let notePath = Path(roundedRect: noteRect, cornerRadius: 5)
                    context.fill(notePath, with: .color(Color.difChip.opacity(0.85)))
                    context.stroke(notePath, with: .color(Color.difHairline), lineWidth: 0.9)
                    drawSequenceText(
                        text,
                        fontSize: 10.5,
                        weight: .regular,
                        color: .difText2,
                        at: CGPoint(x: noteRect.midX, y: noteRect.midY),
                        anchor: .center,
                        in: &context
                    )
                }
            }
        }
        .frame(width: scaledSize.width, height: scaledSize.height)
        .overlay {
            if !isSnapshotRender {
                let labels = computed.selectableLabels.isEmpty
                    ? Self.selectableLabels(diagram: diagram, computed: computed, fontFamily: fontFamily, textStyle: style)
                    : computed.selectableLabels
                if !labels.isEmpty {
                    MermaidTextSelectionOverlay(
                        labels: labels,
                        zoomScale: effectiveZoom,
                        canvasSize: scaledSize,
                        fontFamily: fontFamily,
                        textStyle: style,
                        selectionCoordinator: selectionCoordinator
                    )
                }
            }
        }
    }

    private nonisolated static func selectableLabels(
        diagram: MermaidSequenceDiagram,
        computed: MermaidSequenceLayoutData,
        fontFamily: String?,
        textStyle: MermaidTextStyle
    ) -> [MermaidSelectableLabel] {
        var items: [MermaidSelectableLabel] = []

        if let title = diagram.title, !title.isEmpty {
            items.append(MermaidSelectableLabel.measured(
                text: title,
                anchorPoint: CGPoint(x: computed.size.width * 0.5, y: 16),
                anchor: .center,
                fontSize: 12.5,
                weight: .semibold,
                design: .default,
                alignment: .left,
                explicitLineHeight: nil,
                fontFamily: fontFamily,
                textStyle: textStyle
            ))
        }

        for block in computed.blocks {
            let badgeText = block.label.isEmpty ? block.kind.rawValue : "\(block.kind.rawValue) [\(block.label)]"
            if !badgeText.isEmpty {
                items.append(MermaidSelectableLabel.measured(
                    text: badgeText,
                    anchorPoint: CGPoint(x: block.rect.minX + 7, y: block.rect.minY + 9),
                    anchor: .leading,
                    fontSize: 10,
                    weight: .semibold,
                    design: .default,
                    alignment: .left,
                    explicitLineHeight: nil,
                    fontFamily: fontFamily,
                    textStyle: textStyle
                ))
            }
            for div in block.dividerYs {
                if let divLabel = div.label, !divLabel.isEmpty {
                    items.append(MermaidSelectableLabel.measured(
                        text: "[\(divLabel)]",
                        anchorPoint: CGPoint(x: block.rect.minX + 8, y: div.y + 10),
                        anchor: .leading,
                        fontSize: 10,
                        weight: .medium,
                        design: .default,
                        alignment: .left,
                        explicitLineHeight: nil,
                        fontFamily: fontFamily,
                        textStyle: textStyle
                    ))
                }
            }
        }

        func appendSequenceLabel(
            _ text: String,
            fontSize: CGFloat,
            weight: Font.Weight,
            at point: CGPoint,
            anchor: MermaidSelectableLabel.Anchor,
            alignment: NSTextAlignment
        ) {
            guard !text.isEmpty else { return }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let lineHeight: CGFloat? = if lines.count > 1 {
                MermaidTypography.lineHeight(
                    for: MermaidTypography.ctFont(size: fontSize, weight: weight, family: fontFamily, textStyle: textStyle),
                    extra: 2
                )
            } else {
                nil
            }
            items.append(MermaidSelectableLabel.measured(
                text: text,
                anchorPoint: point,
                anchor: anchor,
                fontSize: fontSize,
                weight: weight,
                design: .default,
                alignment: alignment,
                explicitLineHeight: lineHeight,
                fontFamily: fontFamily,
                textStyle: textStyle
            ))
        }

        for (idx, participant) in diagram.participants.enumerated() {
            let x = computed.columnXs[idx]
            let w = computed.columnWidths[idx]
            let wrappedTitle = idx < computed.wrappedParticipantTitles.count
                ? computed.wrappedParticipantTitles[idx]
                : (participant.isActor ? "◉ \(participant.alias)" : participant.alias)
            let headerRect = CGRect(x: x - w * 0.5, y: computed.headerTopY, width: w, height: computed.headerBoxHeight)
            let footerRect = CGRect(x: x - w * 0.5, y: computed.footerTopY, width: w, height: computed.footerBoxHeight)
            appendSequenceLabel(wrappedTitle, fontSize: 11.5, weight: .semibold, at: CGPoint(x: headerRect.midX, y: headerRect.midY), anchor: .center, alignment: .center)
            appendSequenceLabel(wrappedTitle, fontSize: 11.5, weight: .semibold, at: CGPoint(x: footerRect.midX, y: footerRect.midY), anchor: .center, alignment: .center)
        }

        for row in computed.rows {
            switch row.kind {
            case let .message(number, fromIdx, toIdx, text, _, _):
                let x1 = computed.columnXs[fromIdx]
                let x2 = computed.columnXs[toIdx]
                let labelStr = number.map { "\($0). \(text)" } ?? text
                if fromIdx == toIdx {
                    appendSequenceLabel(labelStr, fontSize: 10.5, weight: .medium, at: CGPoint(x: x1 + 42, y: row.y + row.height * 0.5), anchor: .leading, alignment: .left)
                } else {
                    let arrowY = row.y + row.height - 10
                    appendSequenceLabel(labelStr, fontSize: 11, weight: .medium, at: CGPoint(x: (x1 + x2) * 0.5, y: arrowY - 5), anchor: .bottom, alignment: .center)
                }
            case let .note(position, pIndices, text, boxW):
                let xs = pIndices.map { computed.columnXs[$0] }
                let minX = xs.min() ?? 60
                let maxX = xs.max() ?? 60
                let boxX: CGFloat
                switch position {
                case .over: boxX = (minX + maxX) * 0.5 - boxW * 0.5
                case .leftOf: boxX = minX - boxW - 12
                case .rightOf: boxX = maxX + 12
                }
                let noteRect = CGRect(x: max(12, boxX), y: row.y + 4, width: boxW, height: row.height - 8)
                appendSequenceLabel(text, fontSize: 10.5, weight: .regular, at: CGPoint(x: noteRect.midX, y: noteRect.midY), anchor: .center, alignment: .center)
            }
        }

        return items
    }

    private func drawParticipantBox(_ p: MermaidSequenceParticipant, title: String, rect: CGRect, in context: inout GraphicsContext) {
        let path = Path(roundedRect: rect, cornerRadius: 6)
        context.fill(path, with: .color(Color.difPanel))
        context.stroke(path, with: .color(p.isActor ? Color.difAccent : Color.difHairline), lineWidth: 1.15)
        drawSequenceText(
            title,
            fontSize: 11.5,
            weight: .semibold,
            color: .difText,
            at: CGPoint(x: rect.midX, y: rect.midY),
            anchor: .center,
            in: &context
        )
    }

    private func drawSequenceText(
        _ text: String,
        fontSize: CGFloat,
        weight: Font.Weight,
        color: Color,
        at point: CGPoint,
        anchor: UnitPoint,
        in context: inout GraphicsContext
    ) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.count <= 1 {
            let t = Text(text)
                .font(MermaidTypography.font(size: fontSize, weight: weight, family: fontFamily, textStyle: textStyle))
                .foregroundStyle(color)
            context.draw(t, at: point, anchor: anchor)
            return
        }
        let ctFont = MermaidTypography.ctFont(size: fontSize, weight: weight, family: fontFamily, textStyle: textStyle)
        let lineHeight = MermaidTypography.lineHeight(for: ctFont, extra: 2)
        let totalH = CGFloat(lines.count) * lineHeight
        for (idx, line) in lines.enumerated() {
            let y: CGFloat = if anchor == .bottom {
                point.y - CGFloat(lines.count - 1 - idx) * lineHeight
            } else {
                point.y - totalH * 0.5 + lineHeight * 0.5 + CGFloat(idx) * lineHeight
            }
            let t = Text(line)
                .font(MermaidTypography.font(size: fontSize, weight: weight, family: fontFamily, textStyle: textStyle))
                .foregroundStyle(color)
            context.draw(t, at: CGPoint(x: point.x, y: y), anchor: anchor)
        }
    }

    private func drawHorizontalArrow(in context: inout GraphicsContext, tipX: CGFloat, y: CGFloat, pointingRight: Bool, color: Color) {
        let dir: CGFloat = pointingRight ? -1 : 1
        var head = Path()
        head.move(to: CGPoint(x: tipX, y: y))
        head.addLine(to: CGPoint(x: tipX + dir * 8, y: y - 4))
        head.addLine(to: CGPoint(x: tipX + dir * 8, y: y + 4))
        head.closeSubpath()
        context.fill(head, with: .color(color))
    }

    fileprivate typealias LayoutData = MermaidSequenceLayoutData

    private nonisolated static func measureText(
        _ text: String,
        font: CTFont
    ) -> (width: CGFloat, lineCount: Int, lineHeight: CGFloat) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var maxW: CGFloat = 0
        for line in lines {
            let w = MermaidTypography.measureLineWidth(String(line), font: font)
            maxW = max(maxW, w)
        }
        let lineHeight = MermaidTypography.lineHeight(for: font, extra: 2)
        return (ceil(maxW), max(1, lines.count), lineHeight)
    }

    nonisolated static func computeLayout(for diagram: MermaidSequenceDiagram, fontFamily: String? = nil, textStyle: MermaidTextStyle = .default) -> LayoutData {
        let style = textStyle.merged(fontFamily: fontFamily)
        let pIndex = Dictionary(uniqueKeysWithValues: diagram.participants.enumerated().map { ($1.id, $0) })
        let titleFont = MermaidTypography.ctFont(size: 11.5, weight: .semibold, family: style.fontFamily, textStyle: style)
        let diagramTitleFont = MermaidTypography.ctFont(size: 12.5, weight: .semibold, family: style.fontFamily, textStyle: style)
        let msgFont = MermaidTypography.ctFont(size: 11, weight: .medium, family: style.fontFamily, textStyle: style)
        let selfMsgFont = MermaidTypography.ctFont(size: 10.5, weight: .medium, family: style.fontFamily, textStyle: style)
        let noteFont = MermaidTypography.ctFont(size: 10.5, weight: .regular, family: style.fontFamily, textStyle: style)
        let badgeFont = MermaidTypography.ctFont(size: 10, weight: .semibold, family: style.fontFamily, textStyle: style)

        var wrappedParticipantTitles: [String] = []
        var colWidths: [CGFloat] = []
        var maxParticipantLines = 1
        let participantLineH = MermaidTypography.lineHeight(for: titleFont, extra: 2)
        for p in diagram.participants {
            let rawTitle = p.isActor ? "◉ \(p.alias)" : p.alias
            let lines = MermaidGraphLayoutEngine.wrapText(rawTitle, font: titleFont, maxWidth: 220)
            maxParticipantLines = max(maxParticipantLines, lines.count)
            let wrapped = lines.joined(separator: "\n")
            wrappedParticipantTitles.append(wrapped)
            let w = measureText(wrapped, font: titleFont).width
            colWidths.append(max(84, w + 24))
        }
        let headerBoxHeight = max(34, CGFloat(maxParticipantLines) * participantLineH + 14)
        let footerBoxHeight = max(30, CGFloat(maxParticipantLines) * participantLineH + 12)

        // Compute minimum gap between adjacent columns.
        // Pass 1: cross-column messages; Pass 2: self-messages and notes.
        let count = diagram.participants.count
        var gapAfter = Array(repeating: CGFloat(130), count: max(1, count))
        var preScanMsgNum = 0
        var wrappedCrossByNumber: [Int: String] = [:]
        var selfMessages: [(index: Int, col: Int, label: String)] = []
        var noteEntries: [(position: MermaidNotePosition, indices: [Int], wrapped: String, width: CGFloat)] = []

        func collectHorizontalConstraints(_ elements: [MermaidSequenceElement]) {
            for el in elements {
                switch el {
                case let .message(from, to, text, _, _):
                    preScanMsgNum += 1
                    let label = diagram.autonumber ? "\(preScanMsgNum). \(text)" : text
                    let i = pIndex[from] ?? 0
                    let j = pIndex[to] ?? 0
                    if i != j {
                        let low = min(i, j)
                        let high = max(i, j)
                        let wrapped = MermaidGraphLayoutEngine.wrapText(label, font: msgFont, maxWidth: 360)
                            .joined(separator: "\n")
                        wrappedCrossByNumber[preScanMsgNum] = wrapped
                        let textW = measureText(wrapped, font: msgFont).width + 44
                        let perSpan = ceil(textW / CGFloat(high - low))
                        for c in low..<high {
                            gapAfter[c] = max(gapAfter[c], perSpan)
                        }
                    } else {
                        selfMessages.append((index: preScanMsgNum, col: i, label: label))
                    }

                case let .note(position, participants, text):
                    let indices = participants.compactMap { pIndex[$0] }
                    let wrappedLines = MermaidGraphLayoutEngine.wrapText(text, font: noteFont, maxWidth: 280)
                    let wrapped = wrappedLines.joined(separator: "\n")
                    let measuredW = measureText(wrapped, font: noteFont).width
                    noteEntries.append((position: position, indices: indices, wrapped: wrapped, width: measuredW))

                case let .block(_, _, sections):
                    for sec in sections { collectHorizontalConstraints(sec.elements) }
                }
            }
        }
        collectHorizontalConstraints(diagram.elements)

        var wrappedSelfByNumber: [Int: String] = [:]
        for item in selfMessages {
            let wrapMaxW: CGFloat = item.col + 1 < count
                ? max(300, gapAfter[item.col] - 74)
                : 340
            let wrapped = MermaidGraphLayoutEngine.wrapText(item.label, font: selfMsgFont, maxWidth: wrapMaxW)
                .joined(separator: "\n")
            wrappedSelfByNumber[item.index] = wrapped
            if item.col + 1 < count {
                let textW = measureText(wrapped, font: selfMsgFont).width
                gapAfter[item.col] = max(gapAfter[item.col], 42 + textW + 32)
            }
        }

        for note in noteEntries {
            guard let minIdx = note.indices.min(), let maxIdx = note.indices.max() else { continue }
            let boxW = max(110, note.width + 24)
            switch note.position {
            case .rightOf where maxIdx + 1 < count:
                gapAfter[maxIdx] = max(gapAfter[maxIdx], 12 + boxW + 24)
            case .leftOf where minIdx > 0:
                gapAfter[minIdx - 1] = max(gapAfter[minIdx - 1], 12 + boxW + 24)
            case .over, .leftOf, .rightOf:
                break
            }
        }

        var colXs: [CGFloat] = []
        var xCursor: CGFloat = 24 + (colWidths.first ?? 84) * 0.5
        for idx in diagram.participants.indices {
            colXs.append(xCursor)
            if idx + 1 < diagram.participants.count {
                let minColSep = (colWidths[idx] + colWidths[idx + 1]) * 0.5 + 24
                xCursor += max(minColSep, gapAfter[idx])
            }
        }

        // Shift all columns right if any note on the leftmost participant would clip left.
        var minLeftEdge: CGFloat = 12
        for note in noteEntries {
            guard let minIdx = note.indices.min(), let maxIdx = note.indices.max(), !colXs.isEmpty else { continue }
            let minColX = colXs[minIdx]
            let maxColX = colXs[maxIdx]
            let boxW = max(110, max(note.width + 24, (maxColX - minColX) + (note.indices.count > 1 ? 48 : 110)))
            let boxX: CGFloat
            switch note.position {
            case .over:
                boxX = (minColX + maxColX) * 0.5 - boxW * 0.5
            case .leftOf:
                boxX = minColX - boxW - 12
            case .rightOf:
                boxX = maxColX + 12
            }
            minLeftEdge = min(minLeftEdge, boxX)
        }
        if minLeftEdge < 12 {
            let shift = 12 - minLeftEdge
            colXs = colXs.map { $0 + shift }
        }

        var maxRightX = (colXs.last ?? 100) + (colWidths.last ?? 84) * 0.5 + 28
        if let title = diagram.title, !title.isEmpty {
            maxRightX = max(maxRightX, measureText(title, font: diagramTitleFont).width + 48)
        }

        let hasTitle = !(diagram.title ?? "").isEmpty
        let headerTopY: CGFloat = hasTitle ? 34 : 16
        let headerBottomY = headerTopY + headerBoxHeight
        var yCursor = headerBottomY + 18
        var msgNum = 0
        var noteCursor = 0
        var rows: [FlattenedRow] = []
        var blocks: [BlockFrame] = []

        func walk(_ elements: [MermaidSequenceElement], depth: Int) -> (minX: CGFloat, maxX: CGFloat) {
            var spanMinX = maxRightX
            var spanMaxX: CGFloat = 0

            for el in elements {
                switch el {
                case let .message(from, to, text, isDashed, hasArrow):
                    msgNum += 1
                    let fromIdx = pIndex[from] ?? 0
                    let toIdx = pIndex[to] ?? 0
                    let resolvedText: String
                    let rowH: CGFloat
                    if fromIdx == toIdx {
                        resolvedText = wrappedSelfByNumber[msgNum] ?? (diagram.autonumber ? "\(msgNum). \(text)" : text)
                        let measured = measureText(resolvedText, font: selfMsgFont)
                        rowH = max(46, CGFloat(measured.lineCount) * measured.lineHeight + 24)
                        let rightEdge = colXs[fromIdx] + 42 + measured.width + 32
                        maxRightX = max(maxRightX, rightEdge)
                        spanMinX = min(spanMinX, colXs[fromIdx] - 48)
                        spanMaxX = max(spanMaxX, colXs[fromIdx] + 42 + measured.width + 16)
                    } else {
                        resolvedText = wrappedCrossByNumber[msgNum] ?? (diagram.autonumber ? "\(msgNum). \(text)" : text)
                        let measured = measureText(resolvedText, font: msgFont)
                        rowH = max(38, CGFloat(measured.lineCount) * measured.lineHeight + 22)
                        let midX = (colXs[fromIdx] + colXs[toIdx]) * 0.5
                        let textRight = midX + measured.width * 0.5 + 24
                        maxRightX = max(maxRightX, textRight)
                        spanMinX = min(spanMinX, colXs[min(fromIdx, toIdx)] - 48, midX - measured.width * 0.5 - 16)
                        spanMaxX = max(spanMaxX, colXs[max(fromIdx, toIdx)] + 48, midX + measured.width * 0.5 + 16)
                    }
                    rows.append(FlattenedRow(
                        kind: .message(
                            number: nil,
                            fromIdx: fromIdx,
                            toIdx: toIdx,
                            text: resolvedText,
                            isDashed: isDashed,
                            hasArrow: hasArrow
                        ),
                        y: yCursor,
                        height: rowH
                    ))
                    yCursor += rowH

                case let .note(position, participants, text):
                    let entry = noteCursor < noteEntries.count
                        ? noteEntries[noteCursor]
                        : (position: position, indices: participants.compactMap { pIndex[$0] }, wrapped: text, width: measureText(text, font: noteFont).width)
                    noteCursor += 1
                    let indices = entry.indices
                    let xs = indices.map { colXs[$0] }
                    let minColX = xs.min() ?? 60
                    let maxColX = xs.max() ?? 60
                    let boxW = max(110, max(entry.width + 24, (maxColX - minColX) + (indices.count > 1 ? 48 : 110)))
                    let measured = measureText(entry.wrapped, font: noteFont)
                    let rowH = max(34, CGFloat(measured.lineCount) * measured.lineHeight + 18)
                    rows.append(FlattenedRow(
                        kind: .note(position: position, participantIndices: indices, text: entry.wrapped, boxWidth: boxW),
                        y: yCursor,
                        height: rowH
                    ))
                    let boxX: CGFloat
                    switch position {
                    case .over:
                        boxX = (minColX + maxColX) * 0.5 - boxW * 0.5
                    case .leftOf:
                        boxX = minColX - boxW - 12
                    case .rightOf:
                        boxX = maxColX + 12
                    }
                    let clampedLeft = max(12, boxX)
                    maxRightX = max(maxRightX, clampedLeft + boxW + 24)
                    spanMinX = min(spanMinX, clampedLeft - 8)
                    spanMaxX = max(spanMaxX, clampedLeft + boxW + 8)
                    yCursor += rowH

                case let .block(kind, label, sections):
                    let blockTopY = yCursor
                    yCursor += 24 // space for block header tab
                    var dividers: [(y: CGFloat, label: String?)] = []
                    var innerMinX = maxRightX
                    var innerMaxX: CGFloat = 0

                    for (sIdx, sec) in sections.enumerated() {
                        if sIdx > 0 {
                            dividers.append((y: yCursor, label: sec.label))
                            yCursor += (sec.label?.isEmpty == false) ? 20 : 8
                        }
                        let innerSpan = walk(sec.elements, depth: depth + 1)
                        innerMinX = min(innerMinX, innerSpan.minX)
                        innerMaxX = max(innerMaxX, innerSpan.maxX)
                    }

                    yCursor += 8
                    let badgeText = label.isEmpty ? kind.rawValue : "\(kind.rawValue) [\(label)]"
                    let badgeW = measureText(badgeText, font: badgeFont).width + 24
                    let left = max(12, min(innerMinX, (colXs.first ?? 60) - 36) - CGFloat(depth) * 6)
                    let right = max(innerMaxX, (colXs.last ?? 180) + 36, left + badgeW) + CGFloat(depth) * 6
                    maxRightX = max(maxRightX, right + 20)
                    blocks.append(BlockFrame(
                        kind: kind,
                        label: label,
                        rect: CGRect(x: left, y: blockTopY, width: max(160, right - left), height: yCursor - blockTopY),
                        dividerYs: dividers
                    ))
                    yCursor += 10
                    spanMinX = min(spanMinX, left)
                    spanMaxX = max(spanMaxX, right)
                }
            }
            return (spanMinX, spanMaxX)
        }

        _ = walk(diagram.elements, depth: 0)
        let footerTopY = yCursor + 10
        let totalHeight = footerTopY + footerBoxHeight + 16

        var data = LayoutData(
            columnXs: colXs,
            columnWidths: colWidths,
            wrappedParticipantTitles: wrappedParticipantTitles,
            headerBoxHeight: headerBoxHeight,
            footerBoxHeight: footerBoxHeight,
            headerTopY: headerTopY,
            headerBottomY: headerBottomY,
            footerTopY: footerTopY,
            rows: rows,
            blocks: blocks,
            size: CGSize(width: max(280, ceil(maxRightX)), height: max(160, ceil(totalHeight)))
        )
        data.selectableLabels = Self.selectableLabels(
            diagram: diagram,
            computed: data,
            fontFamily: fontFamily,
            textStyle: textStyle
        )
        return data
    }
}

// MARK: - Pie Chart Canvas

fileprivate struct MermaidPieCanvasView: View {
    let chart: MermaidPieChart
    let zoomScale: CGFloat
    var fontFamily: String? = nil
    var textStyle: MermaidTextStyle = .default

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaMarkdownSelectionCoordinator) private var selectionCoordinator
    @State private var measuredLabels: [MermaidSelectableLabel] = []

    private enum Metrics {
        static let radius: CGFloat = 68
        static let canvasPad: CGFloat = 8
        static let hSpacing: CGFloat = 20
        static let vSpacing: CGFloat = 10
        static let legendMinWidth: CGFloat = 140
        static let legendMaxWidth: CGFloat = 210
        static let legendRowSpacing: CGFloat = 6
        static let legendItemSpacing: CGFloat = 7
        static let swatchSize: CGFloat = 10
        static let outerPadding: CGFloat = 14
        static let titleFontSize: CGFloat = 12.5
        static let labelFontSize: CGFloat = 11.5
        static let valueFontSize: CGFloat = 10.5
    }

    nonisolated static func preferredSize(for chart: MermaidPieChart, zoomScale: CGFloat = 1.0, fontFamily: String? = nil, textStyle: MermaidTextStyle = .default) -> CGSize {
        let style = textStyle.merged(fontFamily: fontFamily)
        let safeScale = zoomScale.isFinite ? max(0.1, min(2.5, zoomScale)) : 1.0
        return MermaidRenderCache.shared.piePreferredSize(for: chart, zoomScale: safeScale, textStyle: style) {
            let diameter = Metrics.radius * 2 * safeScale
            let canvasSide = diameter + Metrics.canvasPad
            let legendWidth = chart.slices.isEmpty
                ? Metrics.legendMinWidth * safeScale
                : Metrics.legendMaxWidth * safeScale
            let hStackWidth = canvasSide + Metrics.hSpacing * safeScale + legendWidth

            var titleWidth: CGFloat = 0
            var titleHeight: CGFloat = 0
            if let title = chart.title, !title.isEmpty {
                let titleFont = MermaidTypography.ctFont(size: Metrics.titleFontSize * safeScale, weight: .semibold, family: style.fontFamily, textStyle: style)
                titleWidth = ceil(MermaidTypography.measureLineWidth(title, font: titleFont))
                titleHeight = MermaidTypography.lineHeight(for: titleFont, extra: 2) + Metrics.vSpacing * safeScale
            }

            let rowFont = MermaidTypography.ctFont(size: Metrics.labelFontSize * safeScale, weight: .medium, family: style.fontFamily, textStyle: style)
            let rowHeight = max(Metrics.swatchSize * safeScale, MermaidTypography.lineHeight(for: rowFont, extra: 2))
            let legendHeight: CGFloat = chart.slices.isEmpty
                ? 0
                : CGFloat(chart.slices.count) * rowHeight + CGFloat(max(0, chart.slices.count - 1)) * (Metrics.legendRowSpacing * safeScale)

            let contentWidth = max(hStackWidth, titleWidth)
            let contentHeight = titleHeight + max(canvasSide, legendHeight)
            return CGSize(
                width: min(MermaidSafetyLimits.maxRenderCanvasPoints, ceil(contentWidth + Metrics.outerPadding * 2 * safeScale)),
                height: min(MermaidSafetyLimits.maxRenderCanvasPoints, ceil(contentHeight + Metrics.outerPadding * 2 * safeScale))
            )
        }
    }

    private static let slicePalette: [Color] = [
        .difAccent,
        .difAdded,
        .difMovedAccent,
        Color(NSColor.dyn(0xD97706, 0xFBBF24)),
        Color(NSColor.dyn(0x0D9488, 0x2DD4BF)),
        Color(NSColor.dyn(0xDB2777, 0xF472B6)),
        .difRemoved,
        Color(NSColor.dyn(0x6366F1, 0x818CF8)),
    ]

    var body: some View {
        let validSlices = chart.slices.filter { $0.value.isFinite && $0.value > 0 }
        let rawTotal = validSlices.reduce(0.0) { $0 + $1.value }
        let total = (rawTotal.isFinite && rawTotal > 0) ? rawTotal : 0
        let safeZoom = zoomScale.isFinite ? max(0.1, min(2.5, zoomScale)) : 1.0
        let radius: CGFloat = Metrics.radius * safeZoom
        let diameter = radius * 2
        let legendWidth: CGFloat = Metrics.legendMaxWidth * safeZoom
        let valueDesign: Font.Design = textStyle.merged(fontFamily: fontFamily).fontFamily == nil ? .monospaced : .default

        VStack(alignment: .leading, spacing: Metrics.vSpacing * safeZoom) {
            if let title = chart.title, !title.isEmpty {
                Text(title)
                    .font(MermaidTypography.font(size: Metrics.titleFontSize * safeZoom, weight: .semibold, family: fontFamily, textStyle: textStyle))
                    .foregroundStyle(Color.difText)
                    .background {
                        if !isSnapshotRender {
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: MermaidPieLabelsPreferenceKey.self,
                                    value: [MermaidSelectableLabel(
                                        text: title,
                                        frame: geo.frame(in: .named("mermaidPie")),
                                        fontSize: Metrics.titleFontSize * safeZoom,
                                        weight: .semibold,
                                        design: .default,
                                        alignment: .left,
                                        explicitLineHeight: nil
                                    )]
                                )
                            }
                        }
                    }
            }

            HStack(alignment: .center, spacing: Metrics.hSpacing * safeZoom) {
                Canvas { context, size in
                    _ = colorScheme
                    guard total > 0 else { return }
                    let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                    var startAngle = Angle.degrees(-90)

                    for (index, slice) in validSlices.enumerated() {
                        let fraction = slice.value / total
                        guard fraction.isFinite, fraction > 0 else { continue }
                        let sweep = Angle.degrees(fraction * 360)
                        let endAngle = startAngle + sweep
                        let color = Self.slicePalette[index % Self.slicePalette.count]

                        var wedge = Path()
                        wedge.move(to: center)
                        wedge.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
                        wedge.closeSubpath()

                        context.fill(wedge, with: .color(color))
                        context.stroke(wedge, with: .color(Color.difPanel), lineWidth: 1.5)
                        startAngle = endAngle
                    }
                }
                .frame(width: diameter + Metrics.canvasPad, height: diameter + Metrics.canvasPad)

                VStack(alignment: .leading, spacing: Metrics.legendRowSpacing * safeZoom) {
                    ForEach(Array(validSlices.enumerated()), id: \.offset) { index, slice in
                        let pct = total > 0 ? (slice.value / total) * 100 : 0
                        let pctText = chart.showData
                            ? String(format: "%.0f%% (%.4g)", pct.isFinite ? pct : 0, slice.value)
                            : String(format: "%.0f%%", pct.isFinite ? pct : 0)
                        HStack(spacing: Metrics.legendItemSpacing * safeZoom) {
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(Self.slicePalette[index % Self.slicePalette.count])
                                .frame(width: Metrics.swatchSize * safeZoom, height: Metrics.swatchSize * safeZoom)
                            Text(slice.label)
                                .font(MermaidTypography.font(size: Metrics.labelFontSize * safeZoom, weight: .medium, family: fontFamily, textStyle: textStyle))
                                .foregroundStyle(Color.difText)
                                .lineLimit(1)
                                .background {
                                    if !isSnapshotRender {
                                        GeometryReader { geo in
                                            Color.clear.preference(
                                                key: MermaidPieLabelsPreferenceKey.self,
                                                value: [MermaidSelectableLabel(
                                                    text: slice.label,
                                                    frame: geo.frame(in: .named("mermaidPie")),
                                                    fontSize: Metrics.labelFontSize * safeZoom,
                                                    weight: .medium,
                                                    design: .default,
                                                    alignment: .left,
                                                    explicitLineHeight: nil,
                                                    isSingleLineTruncated: true
                                                )]
                                            )
                                        }
                                    }
                                }
                            Spacer(minLength: 6)
                            Text(pctText)
                                .font(MermaidTypography.font(
                                    size: Metrics.valueFontSize * safeZoom,
                                    design: valueDesign,
                                    family: fontFamily,
                                    textStyle: textStyle
                                ))
                                .foregroundStyle(Color.difText2)
                                .background {
                                    if !isSnapshotRender {
                                        GeometryReader { geo in
                                            Color.clear.preference(
                                                key: MermaidPieLabelsPreferenceKey.self,
                                                value: [MermaidSelectableLabel(
                                                    text: pctText,
                                                    frame: geo.frame(in: .named("mermaidPie")),
                                                    fontSize: Metrics.valueFontSize * safeZoom,
                                                    weight: .regular,
                                                    design: valueDesign,
                                                    alignment: .left,
                                                    explicitLineHeight: nil
                                                )]
                                            )
                                        }
                                    }
                                }
                        }
                    }
                }
                .frame(minWidth: Metrics.legendMinWidth * safeZoom, maxWidth: legendWidth)
            }
        }
        .padding(Metrics.outerPadding * safeZoom)
        .coordinateSpace(name: "mermaidPie")
        .onPreferenceChange(MermaidPieLabelsPreferenceKey.self) { next in
            if !isSnapshotRender, !Self.labelsApproximatelyEqual(measuredLabels, next) {
                measuredLabels = next
            }
        }
        .overlay {
            if !isSnapshotRender, !measuredLabels.isEmpty {
                MermaidTextSelectionOverlay(
                    labels: measuredLabels,
                    zoomScale: 1.0,
                    fontFamily: fontFamily,
                    textStyle: textStyle,
                    selectionCoordinator: selectionCoordinator
                )
            }
        }
    }

    private static func labelsApproximatelyEqual(_ lhs: [MermaidSelectableLabel], _ rhs: [MermaidSelectableLabel]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.text != b.text
                || a.weight != b.weight
                || a.isMonospaced != b.isMonospaced
                || a.alignmentRaw != b.alignmentRaw
                || a.isSingleLineTruncated != b.isSingleLineTruncated
                || a.explicitLineHeight != b.explicitLineHeight
                || abs(a.fontSize - b.fontSize) > 0.1
                || abs(a.frame.minX - b.frame.minX) > 0.5
                || abs(a.frame.minY - b.frame.minY) > 0.5
                || abs(a.frame.width - b.frame.width) > 0.5
                || abs(a.frame.height - b.frame.height) > 0.5 {
                return false
            }
        }
        return true
    }
}

// MARK: - Fullscreen / Zoom Preview Sheet

struct MermaidFullscreenPreviewSheet: View {
    let diagram: MermaidDiagram
    let sourceCode: String
    var fontFamily: String? = nil
    var textStyle: MermaidTextStyle = .default
    let onCopy: () -> Void
    let onOpenInBrowser: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.almaLiquidGlassEnabled) private var liquidGlassEnabled
    @State private var zoom: CGFloat
    @State private var showSource = false
    @State private var viewportSize: CGSize = .zero

    init(
        diagram: MermaidDiagram,
        sourceCode: String,
        fontFamily: String? = nil,
        textStyle: MermaidTextStyle = .default,
        onCopy: @escaping () -> Void,
        onOpenInBrowser: @escaping () -> Void
    ) {
        self.diagram = diagram
        self.sourceCode = sourceCode
        self.fontFamily = fontFamily
        self.textStyle = textStyle
        self.onCopy = onCopy
        self.onOpenInBrowser = onOpenInBrowser
        let (sheetSize, initialZoom) = Self.preferredLayout(for: diagram, fontFamily: fontFamily, textStyle: textStyle)
        _ = sheetSize
        _zoom = State(initialValue: initialZoom)
    }

    private static func preferredLayout(for diagram: MermaidDiagram, fontFamily: String? = nil, textStyle: MermaidTextStyle = .default) -> (size: CGSize, initialZoom: CGFloat) {
        let content = MermaidDiagramView.preferredContentSize(for: diagram, zoomScale: 1.0, fontFamily: fontFamily, textStyle: textStyle)
        let visible = (NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxW = max(900, floor(visible.width * 0.94))
        let maxH = max(560, floor(visible.height * 0.88))
        let idealW = min(maxW, max(820, ceil(content.width * 1.15) + 80))

        let naturalWidth = max(1, content.width)
        let naturalHeight = max(1, content.height)
        let availableWidth = max(320, idealW - 56)
        let availableHeight = max(320, maxH - 124)
        let fitScale = min(availableWidth / naturalWidth, availableHeight / naturalHeight)
        let maxSafe = MermaidSafetyLimits.maxSafeZoom(for: content)
        let initialZoom: CGFloat
        if fitScale >= 1.15 {
            initialZoom = min(1.15, maxSafe)
        } else if fitScale >= 1.0 {
            initialZoom = min(1.0, maxSafe)
        } else {
            initialZoom = min(maxSafe, max(0.35, min(1.0, fitScale)))
        }

        let idealH = min(maxH, max(480, ceil(content.height * initialZoom) + 124))
        return (CGSize(width: idealW, height: idealH), initialZoom)
    }

    private static func preferredSheetSize(for diagram: MermaidDiagram, fontFamily: String? = nil, textStyle: MermaidTextStyle = .default) -> CGSize {
        preferredLayout(for: diagram, fontFamily: fontFamily, textStyle: textStyle).size
    }

    private func fitZoomToViewport() {
        let natural = MermaidDiagramView.preferredContentSize(for: diagram, zoomScale: 1.0, fontFamily: fontFamily, textStyle: textStyle)
        let naturalWidth = max(1, natural.width)
        let naturalHeight = max(1, natural.height)
        let fallbackSize = Self.preferredSheetSize(for: diagram, fontFamily: fontFamily, textStyle: textStyle)
        let usableWidth = max(240, (viewportSize.width > 60 ? viewportSize.width : fallbackSize.width) - 44)
        let usableHeight = max(240, (viewportSize.height > 60 ? viewportSize.height : (fallbackSize.height - 64)) - 44)
        let fit = min(usableWidth / naturalWidth, usableHeight / naturalHeight)
        let maxZoom = min(2.0, MermaidSafetyLimits.maxSafeZoom(for: natural))
        zoom = max(0.25, min(maxZoom, fit))
    }

    var body: some View {
        let naturalContentSize = MermaidDiagramView.preferredContentSize(for: diagram, zoomScale: 1.0, fontFamily: fontFamily, textStyle: textStyle)
        let maxAllowedZoom = MermaidSafetyLimits.maxSafeZoom(for: naturalContentSize)
        let sheetSize = Self.preferredSheetSize(for: diagram, fontFamily: fontFamily, textStyle: textStyle)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text("mermaid · \(diagram.kindBadge)")
                    .font(.code(12, weight: .semibold))
                    .foregroundStyle(Color.difText)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer()

                if !showSource {
                    HStack(spacing: 4) {
                        Button {
                            zoom = max(0.25, (zoom - 0.15))
                        } label: {
                            Image(systemName: "minus.magnifyingglass")
                                .font(.ui(size: 11, weight: .semibold))
                                .padding(5)
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Zoom out diagram", "缩小图表"))

                        Text("\(Int((zoom * 100).rounded()))%")
                            .font(.code(11))
                            .foregroundStyle(Color.difText2)
                            .lineLimit(1)
                            .frame(minWidth: 40)

                        Button {
                            zoom = min(maxAllowedZoom, (zoom + 0.15))
                        } label: {
                            Image(systemName: "plus.magnifyingglass")
                                .font(.ui(size: 11, weight: .semibold))
                                .padding(5)
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Zoom in diagram", "放大图表"))

                        Button {
                            zoom = min(1.0, maxAllowedZoom)
                        } label: {
                            Text("100%")
                                .font(.code(10.5, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .almaGlassChip()
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .difHelp(L("Reset diagram zoom to 100%", "重置缩放为 100%"))

                        Button {
                            fitZoomToViewport()
                        } label: {
                            Text(L("Fit", "适应"))
                                .font(.ui(size: 10.5, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .almaGlassChip()
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .difHelp(L("Fit diagram to preview window", "按弹窗宽高自适应缩放"))
                    }
                    .foregroundStyle(Color.difText2)
                }

                Button {
                    showSource.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showSource ? "chart.bar.doc.horizontal" : "chevron.left.forwardslash.chevron.right")
                            .font(.ui(size: 10.5, weight: .semibold))
                        Text(showSource ? L("Diagram", "图表") : L("Source", "源码"))
                            .font(.ui(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(Color.difText2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .almaGlassChip()
                }
                .buttonStyle(.plain)
                .difHelp(showSource ? L("Switch back to rendered diagram view", "切换回图表渲染视图") : L("Inspect Mermaid diagram source code", "查看 Mermaid 图表源码"))

                Button(action: onOpenInBrowser) {
                    HStack(spacing: 4) {
                        Image(systemName: "safari")
                            .font(.ui(size: 10.5, weight: .semibold))
                        Text(L("Open in Browser", "在浏览器打开"))
                            .font(.ui(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(Color.difAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .almaGlassChip(tint: .difAccent)
                }
                .buttonStyle(.plain)
                .difHelp(L("Preview diagram in default web browser", "在默认浏览器中预览图表"))

                Button(action: onCopy) {
                    Image(systemName: "doc.on.doc")
                        .font(.ui(size: 11, weight: .semibold))
                        .foregroundStyle(Color.difText2)
                        .padding(5)
                }
                .buttonStyle(.plain)
                .help(L("Copy Mermaid source", "复制 Mermaid 源码"))

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.ui(size: 10, weight: .bold))
                        .foregroundStyle(Color.difText2)
                        .frame(width: 24, height: 24)
                        .almaGlassChip()
                }
                .buttonStyle(.plain)
                .difHelp(L("Close preview", "关闭预览"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background {
                if liquidGlassEnabled {
                    Rectangle().fill(.ultraThinMaterial)
                } else {
                    Color.difPanel
                }
            }

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if showSource {
                ScrollView([.horizontal, .vertical]) {
                    Text(sourceCode)
                        .font(.code(12))
                        .foregroundStyle(Color.difText)
                        .textSelection(.enabled)
                        .padding(16)
                        .frame(
                            minWidth: max(0, viewportSize.width),
                            maxWidth: .infinity,
                            minHeight: max(0, viewportSize.height),
                            alignment: .topLeading
                        )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.difWindow)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                    viewportSize = newSize
                }
            } else {
                ScrollView([.horizontal, .vertical]) {
                    MermaidDiagramView(diagram: diagram, zoomScale: zoom, fontFamily: fontFamily, textStyle: textStyle)
                        .environment(\.almaMermaidDiagramSource, sourceCode)
                        .padding(20)
                        .frame(
                            minWidth: max(0, viewportSize.width),
                            minHeight: max(0, viewportSize.height),
                            alignment: .center
                        )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.difWindow)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                    viewportSize = newSize
                }
            }
        }
        .frame(
            minWidth: sheetSize.width,
            idealWidth: sheetSize.width,
            maxWidth: .infinity,
            minHeight: sheetSize.height,
            idealHeight: sheetSize.height,
            maxHeight: .infinity
        )
        .onChange(of: diagram) { _, newDiagram in
            showSource = false
            zoom = Self.preferredLayout(for: newDiagram, fontFamily: fontFamily, textStyle: textStyle).initialZoom
        }
        .onChange(of: textStyle) { _, newStyle in
            zoom = Self.preferredLayout(for: diagram, fontFamily: fontFamily, textStyle: newStyle).initialZoom
        }
        .environment(\.almaMarkdownSelectionCoordinator, nil)
    }
}

// MARK: - Selectable Mermaid Text Overlay

struct MermaidSelectableLabel: Equatable, Sendable {
    enum Anchor: Sendable {
        case center
        case leading
        case topLeading
        case bottom
    }

    let text: String
    let frame: CGRect
    let fontSize: CGFloat
    let weight: CodeFontWeight
    let isMonospaced: Bool
    let alignmentRaw: Int
    let explicitLineHeight: CGFloat?
    let isSingleLineTruncated: Bool

    var alignment: NSTextAlignment {
        switch alignmentRaw {
        case 1: return .center
        case 2: return .right
        default: return .left
        }
    }

    nonisolated init(
        text: String,
        frame: CGRect,
        fontSize: CGFloat,
        weight: Font.Weight,
        design: Font.Design,
        alignment: NSTextAlignment,
        explicitLineHeight: CGFloat?,
        isSingleLineTruncated: Bool = false
    ) {
        self.text = text
        self.frame = frame
        self.fontSize = fontSize
        self.weight = CodeFontWeight.from(weight)
        self.isMonospaced = (design == .monospaced)
        self.alignmentRaw = switch alignment {
        case .center: 1
        case .right: 2
        default: 0
        }
        self.explicitLineHeight = explicitLineHeight
        self.isSingleLineTruncated = isSingleLineTruncated
    }

    nonisolated static func measured(
        text: String,
        anchorPoint: CGPoint,
        anchor: Anchor,
        fontSize: CGFloat,
        weight: Font.Weight,
        design: Font.Design,
        alignment: NSTextAlignment,
        explicitLineHeight: CGFloat?,
        fontFamily: String?,
        textStyle: MermaidTextStyle
    ) -> MermaidSelectableLabel {
        let effective = textStyle.merged(fontFamily: fontFamily)
        let resolvedFamily = (design == .default) ? effective.fontFamily : nil
        let ctFont = MermaidTypography.ctFont(
            size: fontSize,
            weight: weight,
            design: design,
            family: resolvedFamily,
            textStyle: textStyle
        )
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var maxLineW: CGFloat = 0
        for line in lines {
            maxLineW = max(maxLineW, MermaidTypography.measureLineWidth(String(line), font: ctFont))
        }
        let width = max(4, ceil(maxLineW))
        let lineH = explicitLineHeight ?? ceil(CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont))
        let height = max(lineH, CGFloat(max(1, lines.count)) * lineH)

        let origin: CGPoint = switch anchor {
        case .center:
            CGPoint(x: anchorPoint.x - width * 0.5, y: anchorPoint.y - height * 0.5)
        case .leading:
            CGPoint(x: anchorPoint.x, y: anchorPoint.y - height * 0.5)
        case .topLeading:
            anchorPoint
        case .bottom:
            CGPoint(x: anchorPoint.x - width * 0.5, y: anchorPoint.y - height)
        }

        return MermaidSelectableLabel(
            text: text,
            frame: CGRect(origin: origin, size: CGSize(width: width, height: height)),
            fontSize: fontSize,
            weight: weight,
            design: design,
            alignment: alignment,
            explicitLineHeight: explicitLineHeight
        )
    }
}

private struct MermaidPieLabelsPreferenceKey: PreferenceKey {
    static let defaultValue: [MermaidSelectableLabel] = []

    static func reduce(value: inout [MermaidSelectableLabel], nextValue: () -> [MermaidSelectableLabel]) {
        value.append(contentsOf: nextValue())
    }
}

private struct AlmaMermaidDiagramSourceKey: EnvironmentKey {
    static let defaultValue: String = ""
}

extension EnvironmentValues {
    var almaMermaidDiagramSource: String {
        get { self[AlmaMermaidDiagramSourceKey.self] }
        set { self[AlmaMermaidDiagramSourceKey.self] = newValue }
    }
}

private struct MermaidTextSelectionOverlay: NSViewRepresentable {
    let labels: [MermaidSelectableLabel]
    let zoomScale: CGFloat
    var canvasSize: CGSize = .zero
    let fontFamily: String?
    let textStyle: MermaidTextStyle
    let selectionCoordinator: AlmaMarkdownSelectionCoordinator?
    @Environment(\.almaMermaidDiagramSource) private var mermaidSource

    func makeNSView(context: Context) -> MermaidTextSelectionNSView {
        let view = MermaidTextSelectionNSView.Pool.acquire()
        view.mermaidSource = mermaidSource
        view.update(
            labels: labels,
            zoomScale: zoomScale,
            canvasSize: canvasSize,
            fontFamily: fontFamily,
            textStyle: textStyle,
            selectionCoordinator: selectionCoordinator
        )
        return view
    }

    func updateNSView(_ nsView: MermaidTextSelectionNSView, context: Context) {
        nsView.mermaidSource = mermaidSource
        nsView.update(
            labels: labels,
            zoomScale: zoomScale,
            canvasSize: canvasSize,
            fontFamily: fontFamily,
            textStyle: textStyle,
            selectionCoordinator: selectionCoordinator
        )
    }

    static func dismantleNSView(_ nsView: MermaidTextSelectionNSView, coordinator: ()) {
        MermaidTextSelectionNSView.Pool.release(nsView)
    }
}

/// Transparent TextKit-backed overlay enabling character-level selection, multi-node drag selection,
/// double/triple click, Shift+click, Cmd+A/C, and right-click context menu over rendered Mermaid Canvas diagrams.
@MainActor
final class MermaidTextSelectionNSView: NSView, NSMenuItemValidation, AlmaScrollGatedCursorTarget, AlmaMarkdownCopyActionResponder {
    @MainActor
    enum Pool {
        static let maxPooledViews = 12

        @MainActor
        private final class Storage: RenderCacheTrimmable, @unchecked Sendable {
            static let shared = Storage()

            var views: [MermaidTextSelectionNSView] = []
            nonisolated(unsafe) private var didHideObserver: NSObjectProtocol?

            private init() {
                RenderCacheRegistry.shared.register(
                    target: self,
                    clearOnMainActor: true,
                    appearanceSensitive: false
                )
                didHideObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didHideNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.clear()
                    }
                }
            }

            nonisolated func trim(toByteFraction fraction: Double) {
                guard fraction < 1.0 else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self.clear()
                    }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self.clear()
                        }
                    }
                }
            }

            func clear() {
                for view in views {
                    view.layer?.contents = nil
                }
                views.removeAll(keepingCapacity: false)
            }
        }

        static var count: Int { Storage.shared.views.count }

        static func acquire() -> MermaidTextSelectionNSView {
            if let reused = Storage.shared.views.popLast() {
                return reused
            }
            return MermaidTextSelectionNSView(frame: .zero)
        }

        static func release(_ view: MermaidTextSelectionNSView) {
            view.prepareForReusePool()
            if Storage.shared.views.count < maxPooledViews {
                Storage.shared.views.append(view)
            }
        }

        static func prewarm(count: Int) {
            let target = min(maxPooledViews, max(0, count))
            while Storage.shared.views.count < target {
                Storage.shared.views.append(MermaidTextSelectionNSView(frame: .zero))
            }
        }
    }
    final class Entry {
        let label: MermaidSelectableLabel
        private let nsFont: NSFont
        var selectedRange: NSRange = NSRange(location: 0, length: 0)
        private var cachedTextKit: (storage: NSTextStorage, layoutManager: NSLayoutManager, textContainer: NSTextContainer)?

        init(label: MermaidSelectableLabel, nsFont: NSFont) {
            self.label = label
            self.nsFont = nsFont
        }

        private func ensureTextKit() -> (storage: NSTextStorage, layoutManager: NSLayoutManager, textContainer: NSTextContainer) {
            if let cachedTextKit { return cachedTextKit }
            let pStyle = NSMutableParagraphStyle()
            pStyle.alignment = label.alignment
            if let explicitLH = label.explicitLineHeight {
                pStyle.minimumLineHeight = explicitLH
                pStyle.maximumLineHeight = explicitLH
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: nsFont,
                .paragraphStyle: pStyle,
            ]
            let storage = NSTextStorage(string: label.text, attributes: attrs)
            let layoutManager = NSLayoutManager()
            storage.addLayoutManager(layoutManager)
            let extraWidth: CGFloat = (label.alignment == .left && !label.isSingleLineTruncated) ? 6 : 2
            let container = NSTextContainer(size: NSSize(width: max(4, label.frame.width + extraWidth), height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            if label.isSingleLineTruncated {
                container.maximumNumberOfLines = 1
                container.lineBreakMode = .byTruncatingTail
            }
            layoutManager.addTextContainer(container)
            layoutManager.ensureLayout(for: container)
            let built = (storage, layoutManager, container)
            cachedTextKit = built
            return built
        }

        var storage: NSTextStorage { ensureTextKit().storage }
        var layoutManager: NSLayoutManager { ensureTextKit().layoutManager }
        var textContainer: NSTextContainer { ensureTextKit().textContainer }
        var textUTF16Length: Int { (label.text as NSString).length }
    }

    private struct ClickAnchor {
        let entryIndex: Int
        let charIndex: Int
        let diagramPoint: CGPoint
    }

    private struct ContentSignature: Equatable {
        let labels: [MermaidSelectableLabel]
        let fontFamily: String?
        let textStyle: MermaidTextStyle
    }

    private var entries: [Entry] = []
    private var lastSignature: ContentSignature?
    var mermaidSource: String = ""
    private var zoomScale: CGFloat = 1.0
    private var targetCanvasSize: CGSize = .zero
    private(set) var prefersPlainBackingLayer: Bool = true
    private(set) var hasPlainBackingLayer: Bool = false
    private weak var selectionCoordinator: AlmaMarkdownSelectionCoordinator?
    private var clickAnchor: ClickAnchor?
    private var selectionEndAnchor: ClickAnchor?
    private var needsCursorRefreshAfterScroll: Bool = false
    private var isRegisteredForScrollGate: Bool = false
    nonisolated(unsafe) private var localEventMonitor: Any?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    private var effectiveBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    func syncBackingScale() {
        guard hasPlainBackingLayer, let layer else { return }
        let scale = effectiveBackingScale
        if layer.contentsScale != scale {
            layer.contentsScale = scale
            layer.setNeedsDisplay()
            needsDisplay = true
        }
    }

    private func resolvedReferenceSize() -> CGSize {
        if targetCanvasSize.width > 0, targetCanvasSize.height > 0 {
            return targetCanvasSize
        }
        return bounds.size
    }

    func updateBackingLayerPreference(for canvasSize: CGSize) {
        targetCanvasSize = canvasSize
        prefersPlainBackingLayer = PlainBackingLayerPolicy.canUsePlainLayer(
            size: resolvedReferenceSize(),
            backingScale: effectiveBackingScale
        )
        if superview == nil, wantsLayer, prefersPlainBackingLayer != hasPlainBackingLayer {
            layer?.contents = nil
            wantsLayer = false
            hasPlainBackingLayer = false
        }
    }

    /// Uses a plain RGBA8 `CALayer` for normal Mermaid overlays to avoid AppKit's 4 MB tiled
    /// `_NSViewBackingLayer` pool while falling back to the tiled layer for oversized zoomed diagrams.
    override func makeBackingLayer() -> CALayer {
        let shouldUsePlain = prefersPlainBackingLayer
            && PlainBackingLayerPolicy.canUsePlainLayer(
                size: resolvedReferenceSize(),
                backingScale: effectiveBackingScale
            )
        guard shouldUsePlain else {
            hasPlainBackingLayer = false
            return super.makeBackingLayer()
        }
        hasPlainBackingLayer = true
        let layer = CALayer()
        layer.contentsFormat = .RGBA8Uint
        layer.contentsScale = effectiveBackingScale
        layer.needsDisplayOnBoundsChange = true
        layer.isOpaque = false
        return layer
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        guard hasPlainBackingLayer, let layer else { return }
        let dirty = invalidRect.insetBy(dx: -1, dy: -1).intersection(bounds)
        if invalidRect == frame || dirty.isEmpty || (dirty.width >= bounds.width - 2 && dirty.height >= bounds.height - 2) {
            layer.setNeedsDisplay()
        } else {
            layer.setNeedsDisplay(dirty)
        }
    }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            super.needsDisplay = newValue
            if newValue, hasPlainBackingLayer {
                layer?.setNeedsDisplay()
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackingScale()
        if window == nil {
            unregisterFromScrollGateCursorRefresh()
        } else if needsCursorRefreshAfterScroll, !AlmaScrollInteractionGate.isAnyTimelineScrolling {
            unregisterFromScrollGateCursorRefresh()
            window?.invalidateCursorRects(for: self)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingScale()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if hasPlainBackingLayer, entries.contains(where: { $0.selectedRange.length > 0 }) {
            needsDisplay = true
        }
    }

    deinit {
        if let monitor = localEventMonitor {
            if Thread.isMainThread {
                NSEvent.removeMonitor(monitor)
            } else {
                nonisolated(unsafe) let captured = monitor
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(captured)
                }
            }
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
           let enclosing = enclosingScrollView,
           enclosing.enclosingScrollView != nil,
           !enclosing.hasVerticalScroller || (enclosing.documentView?.bounds.height ?? 0) <= enclosing.contentView.bounds.height + 1.0,
           let target = enclosing.nextResponder {
            target.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }

    func teardown() {
        unregisterFromScrollGateCursorRefresh()
        removeLocalEventMonitor()
        selectionCoordinator?.clearExternalCustomSelectionIfActive(from: self)
        selectionCoordinator = nil
        clearLocalSelectionState()
        layer?.contents = nil
    }

    func prepareForReusePool() {
        teardown()
        entries.removeAll(keepingCapacity: false)
        lastSignature = nil
        mermaidSource = ""
        zoomScale = 1.0
        targetCanvasSize = .zero
        updateBackingLayerPreference(for: .zero)
    }

    private func registerForScrollGateCursorRefresh() {
        guard !isRegisteredForScrollGate else { return }
        isRegisteredForScrollGate = true
        AlmaScrollInteractionGate.registerGlobalCursorTarget(self)
    }

    private func unregisterFromScrollGateCursorRefresh() {
        needsCursorRefreshAfterScroll = false
        if isRegisteredForScrollGate {
            isRegisteredForScrollGate = false
            AlmaScrollInteractionGate.unregisterGlobalCursorTarget(self)
        }
    }

    func scrollGateDidSettleCursorRefresh() {
        let shouldReset = needsCursorRefreshAfterScroll
        unregisterFromScrollGateCursorRefresh()
        guard shouldReset, window != nil, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return }
        window?.invalidateCursorRects(for: self)
    }

    private func requestCursorRectRefresh() {
        if AlmaScrollInteractionGate.isAnyTimelineScrolling {
            needsCursorRefreshAfterScroll = true
            registerForScrollGateCursorRefresh()
        } else {
            window?.invalidateCursorRects(for: self)
        }
    }

    func update(
        labels: [MermaidSelectableLabel],
        zoomScale: CGFloat,
        canvasSize: CGSize = .zero,
        fontFamily: String?,
        textStyle: MermaidTextStyle,
        selectionCoordinator: AlmaMarkdownSelectionCoordinator?
    ) {
        updateBackingLayerPreference(for: canvasSize)
        let safeZoom = zoomScale.isFinite && zoomScale > 0.05 ? zoomScale : 1.0
        let zoomChanged = abs(self.zoomScale - safeZoom) > 0.001
        self.zoomScale = safeZoom

        if self.selectionCoordinator !== selectionCoordinator {
            self.selectionCoordinator?.clearExternalCustomSelectionIfActive(from: self)
            self.selectionCoordinator = selectionCoordinator
            if selectionCoordinator != nil {
                removeLocalEventMonitor()
            }
        }

        let sig = ContentSignature(labels: labels, fontFamily: fontFamily, textStyle: textStyle)
        if sig != lastSignature {
            let prevSelections = entries.map { (text: $0.label.text, range: $0.selectedRange) }
            let prevHadSelection = prevSelections.contains { $0.range.length > 0 }
            let sortedNewTexts = Self.sortedLabels(labels).map(\.text)
            let canPreserveSelectionAcrossZoom = prevHadSelection
                && prevSelections.count == sortedNewTexts.count
                && zip(prevSelections, sortedNewTexts).allSatisfy { $0.text == $1 }

            lastSignature = sig
            rebuildEntries(from: labels, fontFamily: fontFamily, textStyle: textStyle)

            if canPreserveSelectionAcrossZoom {
                for idx in entries.indices {
                    let r = prevSelections[idx].range
                    let nsLen = entries[idx].textUTF16Length
                    let loc = max(0, min(nsLen, r.location))
                    let len = max(0, min(nsLen - loc, r.length))
                    entries[idx].selectedRange = NSRange(location: loc, length: len)
                }
                if let a = clickAnchor, a.entryIndex >= 0, a.entryIndex < entries.count {
                    let nsLen = entries[a.entryIndex].textUTF16Length
                    clickAnchor = ClickAnchor(
                        entryIndex: a.entryIndex,
                        charIndex: max(0, min(nsLen, a.charIndex)),
                        diagramPoint: entries[a.entryIndex].label.frame.origin
                    )
                }
                if let e = selectionEndAnchor, e.entryIndex >= 0, e.entryIndex < entries.count {
                    let nsLen = entries[e.entryIndex].textUTF16Length
                    selectionEndAnchor = ClickAnchor(
                        entryIndex: e.entryIndex,
                        charIndex: max(0, min(nsLen, e.charIndex)),
                        diagramPoint: entries[e.entryIndex].label.frame.origin
                    )
                }
                requestCursorRectRefresh()
                needsDisplay = true
                if !currentSelectedText.isEmpty {
                    publishSelection()
                }
            } else {
                clearLocalSelectionState()
                self.selectionCoordinator?.clearExternalCustomSelectionIfActive(from: self)
                requestCursorRectRefresh()
                needsDisplay = true
            }
        } else if zoomChanged {
            requestCursorRectRefresh()
            needsDisplay = true
            if !currentSelectedText.isEmpty {
                publishSelection()
            }
        }
    }

    private static func sortedLabels(_ labels: [MermaidSelectableLabel]) -> [MermaidSelectableLabel] {
        labels.sorted { lhs, rhs in
            if abs(lhs.frame.minY - rhs.frame.minY) > 6 {
                return lhs.frame.minY < rhs.frame.minY
            }
            return lhs.frame.minX < rhs.frame.minX
        }
    }

    private func rebuildEntries(
        from labels: [MermaidSelectableLabel],
        fontFamily: String?,
        textStyle: MermaidTextStyle
    ) {
        let ordered = Self.sortedLabels(labels)
        let effective = textStyle.merged(fontFamily: fontFamily)
        entries = ordered.map { label in
            let design: Font.Design = label.isMonospaced ? .monospaced : .default
            let resolvedFamily = (design == .default) ? effective.fontFamily : nil
            let nsFont = SystemFonts.resolveNSFont(
                family: resolvedFamily,
                size: effective.scaledPointSize(label.fontSize),
                weight: effective.resolvedWeight(requested: label.weight.swiftUIWeight),
                italic: effective.isItalic,
                design: design
            )
            return Entry(label: label, nsFont: nsFont)
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
        if AlmaScrollInteractionGate.isAnyTimelineScrolling {
            needsCursorRefreshAfterScroll = true
            registerForScrollGateCursorRefresh()
            return
        }
        for entry in entries {
            let scaled = scaledFrame(for: entry).insetBy(dx: -2, dy: -2)
            let visible = scaled.intersection(bounds)
            if !visible.isNull, !visible.isEmpty {
                addCursorRect(visible, cursor: .iBeam)
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !entries.isEmpty else { return }
        let hasAnySelection = entries.contains { $0.selectedRange.length > 0 }
        guard hasAnySelection else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        NSColor.controlAccentColor.withAlphaComponent(0.28).setFill()
        for entry in entries where entry.selectedRange.length > 0 {
            let nsLen = entry.textUTF16Length
            guard entry.selectedRange.location != NSNotFound,
                  entry.selectedRange.location + entry.selectedRange.length <= nsLen else { continue }
            let glyphRange = entry.layoutManager.glyphRange(forCharacterRange: entry.selectedRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { continue }
            entry.layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphRange,
                withinSelectedGlyphRange: glyphRange,
                in: entry.textContainer
            ) { rect, _ in
                let inView = NSRect(
                    x: (entry.label.frame.minX + rect.minX) * self.zoomScale,
                    y: (entry.label.frame.minY + rect.minY) * self.zoomScale,
                    width: rect.width * self.zoomScale,
                    height: rect.height * self.zoomScale
                )
                if inView.intersects(dirtyRect) {
                    inView.fill(using: .sourceOver)
                }
            }
        }
    }

    var currentSelectedText: String {
        let chunks = entries.compactMap { entry -> String? in
            let r = entry.selectedRange
            guard r.location != NSNotFound, r.length > 0 else { return nil }
            let ns = entry.label.text as NSString
            guard r.location + r.length <= ns.length else { return nil }
            let sub = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(in: ns, range: r)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return sub.isEmpty ? nil : sub
        }
        return chunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var selectableLabels: [MermaidSelectableLabel] {
        entries.map(\.label)
    }

    private func scaledFrame(for entry: Entry) -> CGRect {
        CGRect(
            x: entry.label.frame.minX * zoomScale,
            y: entry.label.frame.minY * zoomScale,
            width: entry.label.frame.width * zoomScale,
            height: entry.label.frame.height * zoomScale
        )
    }

    private func selectionBoundingRectInView() -> CGRect? {
        var unionRect: CGRect?
        for entry in entries where entry.selectedRange.length > 0 {
            let nsLen = entry.textUTF16Length
            guard entry.selectedRange.location != NSNotFound,
                  entry.selectedRange.location + entry.selectedRange.length <= nsLen else { continue }
            let glyphRange = entry.layoutManager.glyphRange(forCharacterRange: entry.selectedRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { continue }
            let local = entry.layoutManager.boundingRect(forGlyphRange: glyphRange, in: entry.textContainer)
            let inView = CGRect(
                x: (entry.label.frame.minX + local.minX) * zoomScale,
                y: (entry.label.frame.minY + local.minY) * zoomScale,
                width: max(1, local.width * zoomScale),
                height: max(1, local.height * zoomScale)
            )
            unionRect = unionRect?.union(inView) ?? inView
        }
        return unionRect
    }

    private func diagramPoint(fromWindowPoint winPt: NSPoint) -> CGPoint {
        let local = convert(winPt, from: nil)
        return CGPoint(x: local.x / zoomScale, y: local.y / zoomScale)
    }

    private func hitLabelIndex(at diagramPt: CGPoint) -> Int? {
        entries.firstIndex { $0.label.frame.insetBy(dx: -4, dy: -3).contains(diagramPt) }
    }

    private func charIndex(for diagramPt: CGPoint, in entry: Entry) -> Int {
        let ns = entry.label.text as NSString
        let nsLen = ns.length
        guard nsLen > 0 else { return 0 }
        if diagramPt.y < entry.label.frame.minY - 2 {
            return 0
        }
        if diagramPt.y > entry.label.frame.maxY + 2 {
            return nsLen
        }
        let local = CGPoint(
            x: max(0, min(entry.label.frame.width, diagramPt.x - entry.label.frame.minX)),
            y: max(0, min(entry.label.frame.height, diagramPt.y - entry.label.frame.minY))
        )
        var fraction: CGFloat = 0
        let idx = entry.layoutManager.characterIndex(
            for: local,
            in: entry.textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        let clamped = max(0, min(nsLen, idx))
        guard clamped < nsLen else { return nsLen }
        let composed = ns.rangeOfComposedCharacterSequence(at: clamped)
        if fraction >= 0.5 {
            let unit = ns.character(at: clamped)
            if unit != 0x0A && unit != 0x0D {
                return NSMaxRange(composed)
            }
        }
        return composed.location
    }

    override func mouseDown(with event: NSEvent) {
        guard !entries.isEmpty, let window else {
            super.mouseDown(with: event)
            return
        }
        let diagramPt = diagramPoint(fromWindowPoint: event.locationInWindow)
        let hitIdx = hitLabelIndex(at: diagramPt)

        if event.clickCount >= 3, let hitIdx {
            let nsLen = entries[hitIdx].textUTF16Length
            clearRanges()
            if nsLen > 0 {
                entries[hitIdx].selectedRange = NSRange(location: 0, length: nsLen)
                clickAnchor = ClickAnchor(entryIndex: hitIdx, charIndex: 0, diagramPoint: diagramPt)
                selectionEndAnchor = ClickAnchor(entryIndex: hitIdx, charIndex: nsLen, diagramPoint: diagramPt)
            }
            window.makeFirstResponder(self)
            needsDisplay = true
            publishSelection()
            return
        }

        if event.clickCount == 2, let hitIdx {
            let entry = entries[hitIdx]
            let ns = entry.label.text as NSString
            let nsLen = ns.length
            if nsLen > 0 {
                let rawIdx = min(max(0, charIndex(for: diagramPt, in: entry)), nsLen - 1)
                let cIdx = ns.rangeOfComposedCharacterSequence(at: rawIdx).location
                let wordRange = (entry.storage as NSAttributedString).doubleClick(at: cIdx)
                clearRanges()
                entries[hitIdx].selectedRange = wordRange
                clickAnchor = ClickAnchor(entryIndex: hitIdx, charIndex: wordRange.location, diagramPoint: diagramPt)
                selectionEndAnchor = ClickAnchor(entryIndex: hitIdx, charIndex: NSMaxRange(wordRange), diagramPoint: diagramPt)
                window.makeFirstResponder(self)
                needsDisplay = true
                publishSelection()
                return
            }
        }

        let isShift = event.modifierFlags.contains(.shift)
        if isShift, resolvedShiftOrigin(for: diagramPt) == nil, selectionCoordinator?.hasShiftAnchor == true {
            // Let parent Markdown coordinator handle cross-block Shift+click without wiping Markdown selection.
            super.mouseDown(with: event)
            return
        }
        let originAnchor: ClickAnchor
        if isShift, let resolved = resolvedShiftOrigin(for: diagramPt) {
            originAnchor = resolved
            selectionEndAnchor = nil
            applySelection(from: originAnchor, to: diagramPt, hitIdx: hitIdx)
        } else {
            clearRanges()
            let anchorChar = hitIdx.map { charIndex(for: diagramPt, in: entries[$0]) } ?? 0
            originAnchor = ClickAnchor(entryIndex: hitIdx ?? -1, charIndex: anchorChar, diagramPoint: diagramPt)
        }

        var didDrag = false
        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .greatestFiniteMagnitude,
            mode: .eventTracking
        ) { [weak self] nextEvent, stop in
            guard let self, let nextEvent else {
                stop.pointee = true
                return
            }
            switch nextEvent.type {
            case .leftMouseDragged:
                didDrag = true
                self.autoScrollIfNeeded(locationInWindow: nextEvent.locationInWindow)
                let curPt = self.diagramPoint(fromWindowPoint: nextEvent.locationInWindow)
                let curHit = self.hitLabelIndex(at: curPt)
                self.applySelection(from: originAnchor, to: curPt, hitIdx: curHit)
            case .leftMouseUp:
                stop.pointee = true
                if !didDrag && !isShift {
                    if self.selectionCoordinator?.activeExternalCustomAnchorView === self
                        || !(self.selectionCoordinator?.selectedText.isEmpty ?? true) {
                        self.selectionCoordinator?.clearSelection()
                    }
                    self.clearRanges()
                    self.removeLocalEventMonitor()
                    self.clickAnchor = (hitIdx != nil) ? originAnchor : nil
                    self.selectionEndAnchor = nil
                    self.needsDisplay = true
                    if hitIdx != nil {
                        window.makeFirstResponder(self)
                    }
                    return
                }
                if self.currentSelectedText.isEmpty {
                    self.selectionCoordinator?.clearExternalCustomSelectionIfActive(from: self)
                    self.clearRanges()
                    self.removeLocalEventMonitor()
                    if !isShift {
                        self.clickAnchor = (hitIdx != nil) ? originAnchor : nil
                    }
                    self.selectionEndAnchor = nil
                    self.needsDisplay = true
                } else {
                    self.clickAnchor = originAnchor
                    self.selectionEndAnchor = nil
                    window.makeFirstResponder(self)
                    self.needsDisplay = true
                    self.publishSelection()
                }
            default:
                break
            }
        }
    }

    private func resolvedShiftOrigin(for clickPt: CGPoint) -> ClickAnchor? {
        if let anchor = clickAnchor {
            if let endAnchor = selectionEndAnchor,
               anchor.entryIndex >= 0, anchor.entryIndex < entries.count {
                let entry = entries[anchor.entryIndex]
                let frame = entry.label.frame
                let clickBefore: Bool = if hitLabelIndex(at: clickPt) == anchor.entryIndex
                    || (clickPt.y >= frame.minY - 2 && clickPt.y <= frame.maxY + 2) {
                    charIndex(for: clickPt, in: entry) < anchor.charIndex
                } else {
                    clickPt.y < frame.minY
                }
                return clickBefore ? endAnchor : anchor
            }
            return anchor
        }
        guard let firstIdx = entries.firstIndex(where: { $0.selectedRange.length > 0 }),
              let lastIdx = entries.lastIndex(where: { $0.selectedRange.length > 0 }) else {
            return nil
        }
        let firstFrame = entries[firstIdx].label.frame
        let clickBeforeStart = clickPt.y < firstFrame.minY || (clickPt.y <= firstFrame.maxY && clickPt.x < firstFrame.minX)
        if clickBeforeStart {
            let r = entries[lastIdx].selectedRange
            return ClickAnchor(entryIndex: lastIdx, charIndex: NSMaxRange(r), diagramPoint: CGPoint(x: entries[lastIdx].label.frame.maxX, y: entries[lastIdx].label.frame.midY))
        } else {
            let r = entries[firstIdx].selectedRange
            return ClickAnchor(entryIndex: firstIdx, charIndex: r.location, diagramPoint: CGPoint(x: firstFrame.minX, y: firstFrame.midY))
        }
    }

    private func applySelection(from anchor: ClickAnchor, to curPt: CGPoint, hitIdx: Int?) {
        clearRanges()
        defer { needsDisplay = true }

        // 1. Single-label drag inside the starting label
        if anchor.entryIndex >= 0, anchor.entryIndex < entries.count {
            let startEntry = entries[anchor.entryIndex]
            let stayInStart = (hitIdx == anchor.entryIndex)
                || (hitIdx == nil && startEntry.label.frame.insetBy(dx: -10, dy: -5).contains(curPt))
            if stayInStart {
                let nsLen = startEntry.textUTF16Length
                let a = max(0, min(nsLen, anchor.charIndex))
                let c2 = max(0, min(nsLen, charIndex(for: curPt, in: startEntry)))
                entries[anchor.entryIndex].selectedRange = NSRange(location: min(a, c2), length: abs(c2 - a))
                return
            }
        }

        // 2. Multi-label sweep in reading order (vertical band + horizontal position).
        let dragBackward = curPt.y < anchor.diagramPoint.y - 4
            || (abs(curPt.y - anchor.diagramPoint.y) <= 4 && curPt.x < anchor.diagramPoint.x)
        let startIdx = (anchor.entryIndex >= 0 && anchor.entryIndex < entries.count)
            ? anchor.entryIndex
            : endpointEntryIndex(for: anchor.diagramPoint, pickFirstAfter: !dragBackward)
        let endIdx = hitIdx ?? endpointEntryIndex(for: curPt, pickFirstAfter: dragBackward)

        if let sIdx = startIdx, let eIdx = endIdx {
            let backward: Bool = if sIdx != eIdx {
                eIdx < sIdx
            } else {
                curPt.x < anchor.diagramPoint.x
            }
            let loIdx = backward ? eIdx : sIdx
            let hiIdx = backward ? sIdx : eIdx
            let sChar = (anchor.entryIndex == sIdx) ? anchor.charIndex : charIndex(for: anchor.diagramPoint, in: entries[sIdx])
            let eChar = charIndex(for: curPt, in: entries[eIdx])
            let loChar = backward ? eChar : sChar
            let hiChar = backward ? sChar : eChar

            if loIdx == hiIdx {
                let nsLen = entries[loIdx].textUTF16Length
                let c1 = max(0, min(nsLen, loChar))
                let c2 = max(0, min(nsLen, hiChar))
                entries[loIdx].selectedRange = NSRange(location: min(c1, c2), length: abs(c2 - c1))
                return
            }

            let envMinX = min(anchor.diagramPoint.x, curPt.x, entries[loIdx].label.frame.minX, entries[hiIdx].label.frame.minX) - 44
            let envMaxX = max(anchor.diagramPoint.x, curPt.x, entries[loIdx].label.frame.maxX, entries[hiIdx].label.frame.maxX) + 44

            for idx in loIdx...hiIdx {
                let nsLen = entries[idx].textUTF16Length
                guard nsLen > 0 else { continue }
                if idx == loIdx {
                    let s = max(0, min(nsLen, loChar))
                    entries[idx].selectedRange = NSRange(location: s, length: max(0, nsLen - s))
                } else if idx == hiIdx {
                    let e = max(0, min(nsLen, hiChar))
                    entries[idx].selectedRange = NSRange(location: 0, length: e)
                } else {
                    let frame = entries[idx].label.frame
                    if frame.maxX >= envMinX && frame.minX <= envMaxX {
                        entries[idx].selectedRange = NSRange(location: 0, length: nsLen)
                    }
                }
            }
            return
        }

        // 3. Fallback marquee intersection for drags completely outside label centers
        let dragRect = CGRect(
            x: min(anchor.diagramPoint.x, curPt.x),
            y: min(anchor.diagramPoint.y, curPt.y),
            width: max(1, abs(curPt.x - anchor.diagramPoint.x)),
            height: max(1, abs(curPt.y - anchor.diagramPoint.y))
        )
        for idx in entries.indices where entries[idx].label.frame.intersects(dragRect) {
            entries[idx].selectedRange = NSRange(location: 0, length: entries[idx].textUTF16Length)
        }
    }

    private func endpointEntryIndex(for pt: CGPoint, pickFirstAfter: Bool) -> Int? {
        if let exact = hitLabelIndex(at: pt) {
            return exact
        }
        if pickFirstAfter {
            return entries.firstIndex { entry in
                let f = entry.label.frame
                return pt.y <= f.maxY + 4 && !(pt.y >= f.minY - 4 && pt.x > f.maxX)
            }
        } else {
            return entries.lastIndex { entry in
                let f = entry.label.frame
                return pt.y >= f.minY - 4 && !(pt.y <= f.maxY + 4 && pt.x < f.minX)
            }
        }
    }

    private func autoScrollIfNeeded(locationInWindow: NSPoint) {
        var cursor: NSView? = self
        var scrolledX = false
        var scrolledY = false
        let threshold: CGFloat = 22
        while let scrollView = cursor?.enclosingScrollView {
            cursor = scrollView.superview
            guard let docView = scrollView.documentView else { continue }
            let clipView = scrollView.contentView
            let ptInClip = clipView.convert(locationInWindow, from: nil)
            let bounds = clipView.bounds
            var dx: CGFloat = 0
            var dy: CGFloat = 0
            if !scrolledX, docView.bounds.width > bounds.width + 1 {
                if ptInClip.x < bounds.minX + threshold {
                    dx = -min(24, max(6, (bounds.minX + threshold - ptInClip.x) * 0.45))
                } else if ptInClip.x > bounds.maxX - threshold {
                    dx = min(24, max(6, (ptInClip.x - (bounds.maxX - threshold)) * 0.45))
                }
            }
            if !scrolledY, docView.bounds.height > bounds.height + 1 {
                if clipView.isFlipped {
                    if ptInClip.y < bounds.minY + threshold {
                        dy = -min(24, max(6, (bounds.minY + threshold - ptInClip.y) * 0.45))
                    } else if ptInClip.y > bounds.maxY - threshold {
                        dy = min(24, max(6, (ptInClip.y - (bounds.maxY - threshold)) * 0.45))
                    }
                } else {
                    if ptInClip.y > bounds.maxY - threshold {
                        dy = min(24, max(6, (ptInClip.y - (bounds.maxY - threshold)) * 0.45))
                    } else if ptInClip.y < bounds.minY + threshold {
                        dy = -min(24, max(6, (bounds.minY + threshold - ptInClip.y) * 0.45))
                    }
                }
            }
            guard abs(dx) > 0.5 || abs(dy) > 0.5 else { continue }
            let proposed = NSRect(x: bounds.origin.x + dx, y: bounds.origin.y + dy, width: bounds.width, height: bounds.height)
            let constrained = clipView.constrainBoundsRect(proposed).origin
            if abs(constrained.x - bounds.origin.x) > 0.5 { scrolledX = true }
            if abs(constrained.y - bounds.origin.y) > 0.5 { scrolledY = true }
            if abs(constrained.x - bounds.origin.x) > 0.5 || abs(constrained.y - bounds.origin.y) > 0.5 {
                clipView.scroll(to: constrained)
                scrollView.reflectScrolledClipView(clipView)
            }
            if scrolledX && scrolledY { break }
        }
    }

    private func clearRanges() {
        for idx in entries.indices {
            entries[idx].selectedRange = NSRange(location: 0, length: 0)
        }
    }

    private func clearLocalSelectionState() {
        clearRanges()
        clickAnchor = nil
        selectionEndAnchor = nil
        removeLocalEventMonitor()
    }

    private func installLocalEventMonitorIfNeeded() {
        guard selectionCoordinator == nil, localEventMonitor == nil else { return }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalMonitoredEvent(event)
        }
    }

    private func removeLocalEventMonitor() {
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
    }

    private func handleLocalMonitoredEvent(_ event: NSEvent) -> NSEvent? {
        guard selectionCoordinator == nil, !currentSelectedText.isEmpty else {
            removeLocalEventMonitor()
            return event
        }
        guard let window, event.window === window else {
            return event
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            var cursor: NSView? = self
            while let scrollView = cursor?.enclosingScrollView {
                cursor = scrollView.superview
                for scroller in [scrollView.verticalScroller, scrollView.horizontalScroller].compactMap({ $0 }) {
                    if !scroller.isHidden, scroller.bounds.contains(scroller.convert(event.locationInWindow, from: nil)) {
                        return event
                    }
                }
            }
            let pt = convert(event.locationInWindow, from: nil)
            if !visibleRect.isEmpty, visibleRect.contains(pt) {
                return event
            }
            if let hitView = window.contentView?.hitTest(event.locationInWindow),
               hitView is NSControl || hitView.superview is NSControl {
                return event
            }
            clearLocalSelectionState()
            needsDisplay = true
            return event
        case .keyDown:
            if event.keyCode == 53,
               (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true {
                clearLocalSelectionState()
                needsDisplay = true
                return nil
            }
            return event
        default:
            return event
        }
    }

    private func publishSelection(suppressFloatingPill: Bool = false) {
        let text = currentSelectedText
        guard !text.isEmpty, let rect = selectionBoundingRectInView() else {
            removeLocalEventMonitor()
            selectionCoordinator?.clearExternalCustomSelectionIfActive(from: self)
            return
        }
        if let selectionCoordinator {
            removeLocalEventMonitor()
            selectionCoordinator.updateExternalCustomSelection(
                text: text,
                localRect: rect,
                from: self,
                suppressFloatingPill: suppressFloatingPill,
                onCopyAsMarkdown: { [weak self] completion in
                    guard let self else {
                        completion(false)
                        return
                    }
                    completion(self.copySelectedMarkdown(to: .general))
                }
            ) { [weak self] in
                guard let self else { return }
                self.clearLocalSelectionState()
                self.needsDisplay = true
            }
        } else {
            installLocalEventMonitorIfNeeded()
        }
    }

    @discardableResult
    func copySelectedText(to pasteboard: NSPasteboard) -> Bool {
        let text = currentSelectedText
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    @discardableResult
    func copySelectedMarkdown(to pasteboard: NSPasteboard) -> Bool {
        let text = currentSelectedText
        guard !text.isEmpty else { return false }
        let trimmedSource = mermaidSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let markdown = trimmedSource.isEmpty
            ? text
            : AlmaNativeMarkdownSelectionSerializer.serializeMermaidSource(mermaidSource)
        guard !markdown.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(markdown, forType: .string)
    }

    @objc func copy(_ sender: Any?) {
        copySelectedText(to: .general)
    }

    @objc func copyAsMarkdown(_ sender: Any?) {
        copySelectedMarkdown(to: .general)
    }

    @objc override func selectAll(_ sender: Any?) {
        guard !entries.isEmpty else { return }
        for idx in entries.indices {
            entries[idx].selectedRange = NSRange(location: 0, length: entries[idx].textUTF16Length)
        }
        if let first = entries.first, let last = entries.last {
            clickAnchor = ClickAnchor(entryIndex: 0, charIndex: 0, diagramPoint: first.label.frame.origin)
            selectionEndAnchor = ClickAnchor(entryIndex: entries.count - 1, charIndex: last.textUTF16Length, diagramPoint: CGPoint(x: last.label.frame.maxX, y: last.label.frame.maxY))
        }
        window?.makeFirstResponder(self)
        needsDisplay = true
        publishSelection()
    }

    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:))
            || menuItem.action == #selector(AlmaMarkdownCopyActionResponder.copyAsMarkdown(_:)) {
            return !currentSelectedText.isEmpty
        }
        if menuItem.action == #selector(selectAll(_:)) {
            return !entries.isEmpty
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, !currentSelectedText.isEmpty {
            clearLocalSelectionState()
            needsDisplay = true
            selectionCoordinator?.clearExternalCustomSelectionIfActive(from: self)
            return
        }
        super.keyDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned && !currentSelectedText.isEmpty {
            let capturedVersion = selectionCoordinator?.selectionVersion
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                guard let self, self.window?.firstResponder !== self else { return }
                if let coordinator = self.selectionCoordinator {
                    guard coordinator.activeExternalCustomAnchorView === self,
                          coordinator.selectionVersion == capturedVersion,
                          !coordinator.isAnnotatingCitation,
                          let fr = self.window?.firstResponder as? NSTextView,
                          fr.isEditable else {
                        return
                    }
                    coordinator.clearExternalCustomSelectionIfActive(from: self)
                    self.clearLocalSelectionState()
                    self.needsDisplay = true
                } else {
                    self.clearLocalSelectionState()
                    self.needsDisplay = true
                }
            }
        }
        return resigned
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let diagramPt = diagramPoint(fromWindowPoint: event.locationInWindow)
        if currentSelectedText.isEmpty, let hitIdx = hitLabelIndex(at: diagramPt) {
            let nsLen = entries[hitIdx].textUTF16Length
            if nsLen > 0 {
                entries[hitIdx].selectedRange = NSRange(location: 0, length: nsLen)
                clickAnchor = ClickAnchor(entryIndex: hitIdx, charIndex: 0, diagramPoint: entries[hitIdx].label.frame.origin)
                selectionEndAnchor = ClickAnchor(entryIndex: hitIdx, charIndex: nsLen, diagramPoint: CGPoint(x: entries[hitIdx].label.frame.maxX, y: entries[hitIdx].label.frame.maxY))
                window?.makeFirstResponder(self)
                needsDisplay = true
                publishSelection(suppressFloatingPill: true)
            }
        }

        let menu = NSMenu()
        let hasSelection = !currentSelectedText.isEmpty
        if hasSelection {
            var hasCoordinatorActions = false
            if selectionCoordinator?.onViewerAskSelection != nil {
                let item = NSMenuItem(title: L("Ask Agent…", "向 Agent 提问…"), action: #selector(handleViewerAsk(_:)), keyEquivalent: "")
                item.target = self
                item.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
                menu.addItem(item)
                hasCoordinatorActions = true
            }
            if selectionCoordinator?.onViewerQuoteSelection != nil {
                let item = NSMenuItem(title: L("Insert Selection into Agent Thread", "插入到 Agent 会话输入框"), action: #selector(handleViewerQuote(_:)), keyEquivalent: "")
                item.target = self
                item.image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: nil)
                menu.addItem(item)
                hasCoordinatorActions = true
            }
            if selectionCoordinator?.onAskSelection != nil || selectionCoordinator?.onCiteSelection != nil {
                let item = NSMenuItem(title: L("Cite & Ask in Thread", "引用并在当前会话提问"), action: #selector(handleCiteAndAsk(_:)), keyEquivalent: "")
                item.target = self
                item.image = NSImage(systemSymbolName: "quote.bubble", accessibilityDescription: nil)
                menu.addItem(item)
                hasCoordinatorActions = true
            }
            if selectionCoordinator?.onSideChatSelection != nil {
                let item = NSMenuItem(title: L("Ask in Side Chat", "Side Chat（旁聊）"), action: #selector(handleSideChat(_:)), keyEquivalent: "")
                item.target = self
                item.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)
                menu.addItem(item)
                hasCoordinatorActions = true
            }
            if hasCoordinatorActions {
                menu.addItem(.separator())
            }
            let copyItem = NSMenuItem(title: L("Copy", "复制"), action: #selector(copy(_:)), keyEquivalent: "c")
            copyItem.keyEquivalentModifierMask = .command
            copyItem.target = self
            menu.addItem(copyItem)
            menu.addItem(AlmaMarkdownCopyUI.makeMenuItem(target: self))
        }
        let selectAllItem = NSMenuItem(title: L("Select All", "全选"), action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAllItem.keyEquivalentModifierMask = .command
        selectAllItem.target = self
        menu.addItem(selectAllItem)
        if let documentItems = selectionCoordinator?.makeDocumentContextMenuItems?(), !documentItems.isEmpty {
            if !menu.items.isEmpty {
                menu.addItem(.separator())
            }
            for item in documentItems {
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func handleViewerAsk(_ sender: Any?) {
        selectionCoordinator?.triggerViewerAsk()
    }

    @objc private func handleViewerQuote(_ sender: Any?) {
        selectionCoordinator?.triggerViewerQuote()
    }

    @objc private func handleCiteAndAsk(_ sender: Any?) {
        selectionCoordinator?.triggerAsk()
    }

    @objc private func handleSideChat(_ sender: Any?) {
        selectionCoordinator?.triggerSideChat()
    }
}

// MARK: - Vector SVG Exporter for WebKit Rendering

/// Renders parsed Mermaid diagrams into crisp, theme-reactive vector `<svg>` markup
/// using the exact same layout engines (`MermaidGraphLayoutEngine`, `MermaidSequenceCanvasView`, `MermaidPieCanvasView`)
/// as the native SwiftUI Canvas renderer.
enum MermaidSVGExporter {
    struct ExportResult: Sendable {
        let kindBadge: String
        let svgMarkup: String
        let width: CGFloat
        let height: CGFloat
    }

    nonisolated static func export(
        source: String,
        availableWidth: CGFloat? = nil,
        textStyle: MermaidTextStyle = .default,
        allowOrientationFlip: Bool = true
    ) -> ExportResult? {
        guard case let .parsed(rawDiagram) = MermaidDiagramParser.inspect(source) else {
            return nil
        }
        let diagram = MermaidDiagramView.responsiveDiagram(
            for: rawDiagram,
            availableWidth: availableWidth,
            textStyle: textStyle,
            allowOrientationFlip: allowOrientationFlip
        )
        let style = textStyle
        if let graphLayout = MermaidDiagramView.graphLayout(
            for: diagram,
            fontFamily: style.fontFamily,
            textStyle: style,
            availableWidth: availableWidth
        ) {
            let svg = renderGraphSVG(layout: graphLayout, style: style)
            return ExportResult(
                kindBadge: diagram.kindBadge,
                svgMarkup: svg,
                width: graphLayout.canvasSize.width,
                height: graphLayout.canvasSize.height
            )
        }
        switch diagram {
        case .sequence(let sequence):
            let computed = MermaidRenderCache.shared.sequenceLayout(for: sequence, textStyle: style) {
                MermaidSequenceCanvasView.computeLayout(for: sequence, fontFamily: style.fontFamily, textStyle: style)
            }
            let svg = renderSequenceSVG(diagram: sequence, computed: computed, style: style)
            return ExportResult(
                kindBadge: diagram.kindBadge,
                svgMarkup: svg,
                width: computed.size.width,
                height: computed.size.height
            )
        case .pie(let pie):
            let size = MermaidPieCanvasView.preferredSize(for: pie, zoomScale: 1.0, fontFamily: style.fontFamily, textStyle: style)
            let svg = renderPieSVG(chart: pie, size: size, style: style)
            return ExportResult(
                kindBadge: diagram.kindBadge,
                svgMarkup: svg,
                width: size.width,
                height: size.height
            )
        case .flowchart, .state, .classDiagram, .erDiagram:
            return nil
        }
    }

    private nonisolated static func esc(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count + 8)
        for ch in s {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
    }

    private nonisolated static func fmt(_ v: CGFloat) -> String {
        String(format: "%.2f", Double(v))
    }

    private nonisolated static func fontCSS(size: CGFloat, weight: String = "500", style: MermaidTextStyle, monoFallback: Bool = false) -> String {
        let scaled = style.scaledPointSize(size)
        let fam: String
        if let f = style.fontFamily, !f.isEmpty {
            fam = "'\(esc(f))', -apple-system, BlinkMacSystemFont, sans-serif"
        } else if monoFallback {
            fam = "ui-monospace, SFMono-Regular, Menlo, monospace"
        } else {
            fam = "-apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif"
        }
        let fontStyle = style.isItalic ? "italic" : "normal"
        let fontWeight = style.isBold ? "700" : weight
        return "font-family: \(fam); font-size: \(fmt(scaled))px; font-weight: \(fontWeight); font-style: \(fontStyle);"
    }

    private nonisolated static func appendMultilineText(
        into svg: inout String,
        text: String,
        x: CGFloat,
        y: CGFloat,
        lineHeight: CGFloat,
        anchor: String,
        dominantBaseline: String = "central",
        fill: String,
        cssStyle: String
    ) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return }
        if lines.count == 1 {
            svg += "<text x=\"\(fmt(x))\" y=\"\(fmt(y))\" text-anchor=\"\(anchor)\" dominant-baseline=\"\(dominantBaseline)\" fill=\"\(fill)\" style=\"\(cssStyle)\">\(esc(lines[0]))</text>"
            return
        }
        let totalH = CGFloat(lines.count) * lineHeight
        let startY: CGFloat = dominantBaseline == "hanging"
            ? y
            : (dominantBaseline == "auto" ? y - CGFloat(lines.count - 1) * lineHeight : y - totalH * 0.5 + lineHeight * 0.5)
        for (idx, line) in lines.enumerated() {
            let ly = startY + CGFloat(idx) * lineHeight
            svg += "<text x=\"\(fmt(x))\" y=\"\(fmt(ly))\" text-anchor=\"\(anchor)\" dominant-baseline=\"\(dominantBaseline)\" fill=\"\(fill)\" style=\"\(cssStyle)\">\(esc(line))</text>"
        }
    }

    private nonisolated static func renderGraphSVG(layout: GraphLayoutResult, style: MermaidTextStyle) -> String {
        let w = max(1, layout.canvasSize.width)
        let h = max(1, layout.canvasSize.height)
        var svg = "<svg class=\"dif-mermaid-svg\" xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(fmt(w)) \(fmt(h))\" width=\"\(fmt(w))\" height=\"\(fmt(h))\">"

        // 1. Subgraphs
        let sgFont = fontCSS(size: 10.5, weight: "600", style: style)
        for sg in layout.subgraphs where !sg.frame.isEmpty {
            let f = sg.frame
            svg += "<rect x=\"\(fmt(f.minX))\" y=\"\(fmt(f.minY))\" width=\"\(fmt(f.width))\" height=\"\(fmt(f.height))\" rx=\"9\" ry=\"9\" fill=\"var(--dif-mermaid-chip, var(--dif-chip))\" stroke=\"var(--dif-accent)\" stroke-opacity=\"0.45\" stroke-width=\"1\" stroke-dasharray=\"5 4\"/>"
            svg += "<text x=\"\(fmt(f.minX + 10))\" y=\"\(fmt(f.minY + 13))\" text-anchor=\"start\" dominant-baseline=\"central\" fill=\"var(--dif-text2)\" style=\"\(sgFont)\">\(esc(sg.title))</text>"
        }

        // 2. Edges & Arrowheads
        for routed in layout.routedEdges {
            guard let firstSeg = routed.segments.first else { continue }
            var d = "M \(fmt(firstSeg.start.x)) \(fmt(firstSeg.start.y))"
            for seg in routed.segments {
                d += " C \(fmt(seg.c1.x)) \(fmt(seg.c1.y)), \(fmt(seg.c2.x)) \(fmt(seg.c2.y)), \(fmt(seg.end.x)) \(fmt(seg.end.y))"
            }
            let lw: CGFloat = routed.style == .thick ? 2.4 : 1.35
            let dashAttr = routed.style == .dashed ? " stroke-dasharray=\"5 4\"" : ""
            let strokeColor = routed.style == .thick ? "var(--dif-accent)" : "var(--dif-text2)"
            let strokeOpacity = routed.style == .thick ? "0.85" : "0.72"
            svg += "<path d=\"\(d)\" fill=\"none\" stroke=\"\(strokeColor)\" stroke-opacity=\"\(strokeOpacity)\" stroke-width=\"\(fmt(lw))\" stroke-linecap=\"round\"\(dashAttr)/>"

            if routed.hasArrow {
                let len = hypot(routed.endTangent.x, routed.endTangent.y)
                if len > 0.001 {
                    let ux = routed.endTangent.x / len
                    let uy = routed.endTangent.y / len
                    let arrowLen: CGFloat = 8.5
                    let arrowHalfW: CGFloat = 4.2
                    let base = CGPoint(x: routed.endPoint.x - ux * arrowLen, y: routed.endPoint.y - uy * arrowLen)
                    let perpX = -uy * arrowHalfW
                    let perpY = ux * arrowHalfW
                    let pts = "\(fmt(routed.endPoint.x)),\(fmt(routed.endPoint.y)) \(fmt(base.x + perpX)),\(fmt(base.y + perpY)) \(fmt(base.x - perpX)),\(fmt(base.y - perpY))"
                    svg += "<polygon points=\"\(pts)\" fill=\"\(strokeColor)\" fill-opacity=\"\(strokeOpacity)\"/>"
                }
            }
        }

        // 3. Edge Label Pills
        let pillFont = fontCSS(size: 10, weight: "500", style: style)
        for routed in layout.routedEdges {
            guard let label = routed.wrappedLabel ?? routed.label,
                  !label.isEmpty,
                  let point = routed.labelPoint,
                  let pillRect = routed.pillRect else { continue }
            svg += "<rect x=\"\(fmt(pillRect.minX))\" y=\"\(fmt(pillRect.minY))\" width=\"\(fmt(pillRect.width))\" height=\"\(fmt(pillRect.height))\" rx=\"5\" ry=\"5\" fill=\"var(--dif-mermaid-node, var(--dif-panel))\" stroke=\"var(--dif-mermaid-border, var(--dif-hairline))\" stroke-width=\"0.85\"/>"
            appendMultilineText(
                into: &svg,
                text: label,
                x: point.x,
                y: point.y,
                lineHeight: style.scaledPointSize(13),
                anchor: "middle",
                fill: "var(--dif-text)",
                cssStyle: pillFont
            )
        }

        // 4. Nodes
        let nodeTitleFont = fontCSS(size: 12, weight: "500", style: style)
        let compTitleFont = fontCSS(size: 11.5, weight: "600", style: style)
        let compBodyFont = fontCSS(size: 10, weight: "400", style: style, monoFallback: style.fontFamily == nil)
        for node in layout.nodes {
            let f = node.frame
            if node.isStartTerminal {
                svg += "<ellipse cx=\"\(fmt(f.midX))\" cy=\"\(fmt(f.midY))\" rx=\"\(fmt(f.width * 0.5))\" ry=\"\(fmt(f.height * 0.5))\" fill=\"var(--dif-accent)\"/>"
                continue
            }
            if node.isEndTerminal {
                svg += "<ellipse cx=\"\(fmt(f.midX))\" cy=\"\(fmt(f.midY))\" rx=\"\(fmt(f.width * 0.5))\" ry=\"\(fmt(f.height * 0.5))\" fill=\"none\" stroke=\"var(--dif-accent)\" stroke-width=\"1.8\"/>"
                let inner = f.insetBy(dx: 5, dy: 5)
                svg += "<ellipse cx=\"\(fmt(inner.midX))\" cy=\"\(fmt(inner.midY))\" rx=\"\(fmt(max(1, inner.width * 0.5)))\" ry=\"\(fmt(max(1, inner.height * 0.5)))\" fill=\"var(--dif-accent)\"/>"
                continue
            }

            let border = node.shape == .diamond ? "var(--dif-accent)" : "var(--dif-mermaid-border, var(--dif-hairline))"
            let borderOpacity = node.shape == .diamond ? "0.75" : "1"
            switch node.shape {
            case .rect:
                svg += "<rect x=\"\(fmt(f.minX))\" y=\"\(fmt(f.minY))\" width=\"\(fmt(f.width))\" height=\"\(fmt(f.height))\" rx=\"4\" ry=\"4\" fill=\"var(--dif-mermaid-node, var(--dif-panel))\" stroke=\"\(border)\" stroke-opacity=\"\(borderOpacity)\" stroke-width=\"1.1\"/>"
            case .rounded:
                svg += "<rect x=\"\(fmt(f.minX))\" y=\"\(fmt(f.minY))\" width=\"\(fmt(f.width))\" height=\"\(fmt(f.height))\" rx=\"10\" ry=\"10\" fill=\"var(--dif-mermaid-node, var(--dif-panel))\" stroke=\"\(border)\" stroke-opacity=\"\(borderOpacity)\" stroke-width=\"1.1\"/>"
            case .stadium:
                let r = f.height * 0.5
                svg += "<rect x=\"\(fmt(f.minX))\" y=\"\(fmt(f.minY))\" width=\"\(fmt(f.width))\" height=\"\(fmt(f.height))\" rx=\"\(fmt(r))\" ry=\"\(fmt(r))\" fill=\"var(--dif-mermaid-node, var(--dif-panel))\" stroke=\"\(border)\" stroke-opacity=\"\(borderOpacity)\" stroke-width=\"1.1\"/>"
            case .circle:
                svg += "<ellipse cx=\"\(fmt(f.midX))\" cy=\"\(fmt(f.midY))\" rx=\"\(fmt(f.width * 0.5))\" ry=\"\(fmt(f.height * 0.5))\" fill=\"var(--dif-mermaid-node, var(--dif-panel))\" stroke=\"\(border)\" stroke-opacity=\"\(borderOpacity)\" stroke-width=\"1.1\"/>"
            case .diamond:
                let pts = "\(fmt(f.midX)),\(fmt(f.minY)) \(fmt(f.maxX)),\(fmt(f.midY)) \(fmt(f.midX)),\(fmt(f.maxY)) \(fmt(f.minX)),\(fmt(f.midY))"
                svg += "<polygon points=\"\(pts)\" fill=\"var(--dif-mermaid-chip, var(--dif-chip))\" stroke=\"\(border)\" stroke-opacity=\"\(borderOpacity)\" stroke-width=\"1.2\"/>"
            case .database:
                let eh: CGFloat = 10
                let d = "M \(fmt(f.minX)) \(fmt(f.minY + eh * 0.5)) L \(fmt(f.minX)) \(fmt(f.maxY - eh * 0.5)) C \(fmt(f.minX)) \(fmt(f.maxY + 2)), \(fmt(f.maxX)) \(fmt(f.maxY + 2)), \(fmt(f.maxX)) \(fmt(f.maxY - eh * 0.5)) L \(fmt(f.maxX)) \(fmt(f.minY + eh * 0.5)) Z"
                svg += "<path d=\"\(d)\" fill=\"var(--dif-mermaid-node, var(--dif-panel))\" stroke=\"\(border)\" stroke-width=\"1.1\"/>"
                svg += "<ellipse cx=\"\(fmt(f.midX))\" cy=\"\(fmt(f.minY + eh * 0.5))\" rx=\"\(fmt(f.width * 0.5))\" ry=\"\(fmt(eh * 0.5))\" fill=\"var(--dif-mermaid-chip, var(--dif-chip))\" stroke=\"\(border)\" stroke-width=\"1.1\"/>"
            }

            if node.subtitleLines.isEmpty && node.compartmentHeaderHeight <= 0 {
                let wrapped = (node.wrappedTitleLines.isEmpty ? [node.title] : node.wrappedTitleLines).joined(separator: "\n")
                let centerY = node.shape == .database ? f.midY + 4 : f.midY
                appendMultilineText(
                    into: &svg,
                    text: wrapped,
                    x: f.midX,
                    y: centerY,
                    lineHeight: style.scaledPointSize(16),
                    anchor: "middle",
                    fill: "var(--dif-text)",
                    cssStyle: nodeTitleFont
                )
            } else {
                let titleLines = node.wrappedTitleLines.isEmpty
                    ? node.title.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                    : node.wrappedTitleLines
                let headerHeight = node.compartmentHeaderHeight > 0
                    ? min(f.height, node.compartmentHeaderHeight)
                    : CGFloat(max(1, titleLines.count)) * 16 + 12
                let headerRect = CGRect(x: f.minX, y: f.minY, width: f.width, height: headerHeight)
                svg += "<rect x=\"\(fmt(headerRect.minX))\" y=\"\(fmt(headerRect.minY))\" width=\"\(fmt(headerRect.width))\" height=\"\(fmt(headerRect.height))\" rx=\"4\" ry=\"4\" fill=\"var(--dif-chip)\" fill-opacity=\"0.65\"/>"
                appendMultilineText(
                    into: &svg,
                    text: titleLines.joined(separator: "\n"),
                    x: headerRect.midX,
                    y: headerRect.midY,
                    lineHeight: style.scaledPointSize(15),
                    anchor: "middle",
                    fill: "var(--dif-text)",
                    cssStyle: compTitleFont
                )
                let bodyLines = node.wrappedSubtitleLines.isEmpty ? node.subtitleLines : node.wrappedSubtitleLines
                if !bodyLines.isEmpty {
                    svg += "<line x1=\"\(fmt(f.minX))\" y1=\"\(fmt(headerRect.maxY))\" x2=\"\(fmt(f.maxX))\" y2=\"\(fmt(headerRect.maxY))\" stroke=\"var(--dif-hairline)\" stroke-width=\"0.9\"/>"
                    appendMultilineText(
                        into: &svg,
                        text: bodyLines.joined(separator: "\n"),
                        x: f.minX + 9,
                        y: headerRect.maxY + 6,
                        lineHeight: style.scaledPointSize(13.5),
                        anchor: "start",
                        dominantBaseline: "hanging",
                        fill: "var(--dif-text2)",
                        cssStyle: compBodyFont
                    )
                }
            }
        }

        svg += "</svg>"
        return svg
    }

    private nonisolated static func renderSequenceSVG(
        diagram: MermaidSequenceDiagram,
        computed: MermaidSequenceLayoutData,
        style: MermaidTextStyle
    ) -> String {
        let w = max(1, computed.size.width)
        let h = max(1, computed.size.height)
        var svg = "<svg class=\"dif-mermaid-svg\" xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(fmt(w)) \(fmt(h))\" width=\"\(fmt(w))\" height=\"\(fmt(h))\">"

        if let title = diagram.title, !title.isEmpty {
            let titleFont = fontCSS(size: 12.5, weight: "600", style: style)
            svg += "<text x=\"\(fmt(w * 0.5))\" y=\"16\" text-anchor=\"middle\" dominant-baseline=\"central\" fill=\"var(--dif-text)\" style=\"\(titleFont)\">\(esc(title))</text>"
        }

        for x in computed.columnXs {
            svg += "<line x1=\"\(fmt(x))\" y1=\"\(fmt(computed.headerBottomY))\" x2=\"\(fmt(x))\" y2=\"\(fmt(computed.footerTopY))\" stroke=\"var(--dif-hairline)\" stroke-width=\"1.1\" stroke-dasharray=\"4 4\"/>"
        }

        let blockBadgeFont = fontCSS(size: 10, weight: "600", style: style)
        let divFont = fontCSS(size: 10, weight: "500", style: style)
        for block in computed.blocks {
            let r = block.rect
            svg += "<rect x=\"\(fmt(r.minX))\" y=\"\(fmt(r.minY))\" width=\"\(fmt(r.width))\" height=\"\(fmt(r.height))\" rx=\"6\" ry=\"6\" fill=\"var(--dif-chip)\" fill-opacity=\"0.24\" stroke=\"var(--dif-accent)\" stroke-opacity=\"0.45\" stroke-width=\"1\"/>"
            let badgeText = block.label.isEmpty ? block.kind.rawValue : "\(block.kind.rawValue) [\(block.label)]"
            let estW = min(r.width - 12, CGFloat(badgeText.count) * 6.5 + 16)
            svg += "<rect x=\"\(fmt(r.minX))\" y=\"\(fmt(r.minY))\" width=\"\(fmt(estW))\" height=\"18\" rx=\"4\" ry=\"4\" fill=\"var(--dif-selection)\" fill-opacity=\"0.6\"/>"
            svg += "<text x=\"\(fmt(r.minX + 7))\" y=\"\(fmt(r.minY + 9))\" text-anchor=\"start\" dominant-baseline=\"central\" fill=\"var(--dif-accent)\" style=\"\(blockBadgeFont)\">\(esc(badgeText))</text>"
            for div in block.dividerYs {
                svg += "<line x1=\"\(fmt(r.minX))\" y1=\"\(fmt(div.y))\" x2=\"\(fmt(r.maxX))\" y2=\"\(fmt(div.y))\" stroke=\"var(--dif-accent)\" stroke-opacity=\"0.45\" stroke-width=\"0.9\" stroke-dasharray=\"4 3\"/>"
                if let divLabel = div.label, !divLabel.isEmpty {
                    svg += "<text x=\"\(fmt(r.minX + 8))\" y=\"\(fmt(div.y + 10))\" text-anchor=\"start\" dominant-baseline=\"central\" fill=\"var(--dif-text2)\" style=\"\(divFont)\">[\(esc(divLabel))]</text>"
                }
            }
        }

        let partFont = fontCSS(size: 11.5, weight: "600", style: style)
        for (idx, participant) in diagram.participants.enumerated() {
            let x = computed.columnXs[idx]
            let pw = computed.columnWidths[idx]
            let wrappedTitle = idx < computed.wrappedParticipantTitles.count
                ? computed.wrappedParticipantTitles[idx]
                : (participant.isActor ? "◉ \(participant.alias)" : participant.alias)
            let border = participant.isActor ? "var(--dif-accent)" : "var(--dif-mermaid-border, var(--dif-hairline))"
            for rect in [
                CGRect(x: x - pw * 0.5, y: computed.headerTopY, width: pw, height: computed.headerBoxHeight),
                CGRect(x: x - pw * 0.5, y: computed.footerTopY, width: pw, height: computed.footerBoxHeight),
            ] {
                svg += "<rect x=\"\(fmt(rect.minX))\" y=\"\(fmt(rect.minY))\" width=\"\(fmt(rect.width))\" height=\"\(fmt(rect.height))\" rx=\"6\" ry=\"6\" fill=\"var(--dif-mermaid-node, var(--dif-panel))\" stroke=\"\(border)\" stroke-width=\"1.15\"/>"
                appendMultilineText(
                    into: &svg,
                    text: wrappedTitle,
                    x: rect.midX,
                    y: rect.midY,
                    lineHeight: style.scaledPointSize(15),
                    anchor: "middle",
                    fill: "var(--dif-text)",
                    cssStyle: partFont
                )
            }
        }

        let msgFont = fontCSS(size: 11, weight: "500", style: style)
        let selfMsgFont = fontCSS(size: 10.5, weight: "500", style: style)
        let noteFont = fontCSS(size: 10.5, weight: "400", style: style)
        for row in computed.rows {
            switch row.kind {
            case let .message(number, fromIdx, toIdx, text, isDashed, hasArrow):
                let x1 = computed.columnXs[fromIdx]
                let x2 = computed.columnXs[toIdx]
                let labelStr = number.map { "\($0). \(text)" } ?? text
                let strokeColor = isDashed ? "var(--dif-text2)" : "var(--dif-accent)"
                let strokeOpacity = isDashed ? "0.8" : "1"
                let lw: CGFloat = isDashed ? 1.35 : 1.45
                let dash = isDashed ? " stroke-dasharray=\"5 4\"" : ""
                if fromIdx == toIdx {
                    let midY = row.y + row.height * 0.5
                    let yTop = midY - 9
                    let yBot = midY + 9
                    svg += "<polyline points=\"\(fmt(x1)),\(fmt(yTop)) \(fmt(x1 + 36)),\(fmt(yTop)) \(fmt(x1 + 36)),\(fmt(yBot)) \(fmt(x1)),\(fmt(yBot))\" fill=\"none\" stroke=\"\(strokeColor)\" stroke-opacity=\"\(strokeOpacity)\" stroke-width=\"\(fmt(lw))\" stroke-linecap=\"round\"\(dash)/>"
                    if hasArrow {
                        let pts = "\(fmt(x1)),\(fmt(yBot)) \(fmt(x1 + 8)),\(fmt(yBot - 4)) \(fmt(x1 + 8)),\(fmt(yBot + 4))"
                        svg += "<polygon points=\"\(pts)\" fill=\"\(strokeColor)\" fill-opacity=\"\(strokeOpacity)\"/>"
                    }
                    if !labelStr.isEmpty {
                        appendMultilineText(
                            into: &svg,
                            text: labelStr,
                            x: x1 + 42,
                            y: midY,
                            lineHeight: style.scaledPointSize(14),
                            anchor: "start",
                            fill: "var(--dif-text)",
                            cssStyle: selfMsgFont
                        )
                    }
                } else {
                    let arrowY = row.y + row.height - 10
                    svg += "<line x1=\"\(fmt(x1))\" y1=\"\(fmt(arrowY))\" x2=\"\(fmt(x2))\" y2=\"\(fmt(arrowY))\" stroke=\"\(strokeColor)\" stroke-opacity=\"\(strokeOpacity)\" stroke-width=\"\(fmt(lw))\" stroke-linecap=\"round\"\(dash)/>"
                    if hasArrow {
                        let dir: CGFloat = x2 > x1 ? -1 : 1
                        let pts = "\(fmt(x2)),\(fmt(arrowY)) \(fmt(x2 + dir * 8)),\(fmt(arrowY - 4)) \(fmt(x2 + dir * 8)),\(fmt(arrowY + 4))"
                        svg += "<polygon points=\"\(pts)\" fill=\"\(strokeColor)\" fill-opacity=\"\(strokeOpacity)\"/>"
                    }
                    if !labelStr.isEmpty {
                        appendMultilineText(
                            into: &svg,
                            text: labelStr,
                            x: (x1 + x2) * 0.5,
                            y: arrowY - 5,
                            lineHeight: style.scaledPointSize(14),
                            anchor: "middle",
                            dominantBaseline: "auto",
                            fill: "var(--dif-text)",
                            cssStyle: msgFont
                        )
                    }
                }
            case let .note(position, pIndices, text, boxW):
                let xs = pIndices.map { computed.columnXs[$0] }
                let minX = xs.min() ?? 60
                let maxX = xs.max() ?? 60
                let boxX: CGFloat = switch position {
                case .over: (minX + maxX) * 0.5 - boxW * 0.5
                case .leftOf: minX - boxW - 12
                case .rightOf: maxX + 12
                }
                let noteRect = CGRect(x: max(12, boxX), y: row.y + 4, width: boxW, height: row.height - 8)
                svg += "<rect x=\"\(fmt(noteRect.minX))\" y=\"\(fmt(noteRect.minY))\" width=\"\(fmt(noteRect.width))\" height=\"\(fmt(noteRect.height))\" rx=\"5\" ry=\"5\" fill=\"var(--dif-chip)\" fill-opacity=\"0.85\" stroke=\"var(--dif-hairline)\" stroke-width=\"0.9\"/>"
                appendMultilineText(
                    into: &svg,
                    text: text,
                    x: noteRect.midX,
                    y: noteRect.midY,
                    lineHeight: style.scaledPointSize(14),
                    anchor: "middle",
                    fill: "var(--dif-text2)",
                    cssStyle: noteFont
                )
            }
        }

        svg += "</svg>"
        return svg
    }

    private nonisolated static func renderPieSVG(chart: MermaidPieChart, size: CGSize, style: MermaidTextStyle) -> String {
        let validSlices = chart.slices.filter { $0.value.isFinite && $0.value > 0 }
        let rawTotal = validSlices.reduce(0.0) { $0 + $1.value }
        let total = (rawTotal.isFinite && rawTotal > 0) ? rawTotal : 0
        let w = max(1, size.width)
        let h = max(1, size.height)
        let pad: CGFloat = 14
        let radius: CGFloat = 68
        let hasTitle = !(chart.title ?? "").isEmpty
        let titleHeight: CGFloat = hasTitle ? 26 : 0
        let centerX = pad + radius + 4
        let centerY = pad + titleHeight + radius + 4

        let sliceColors = [
            "var(--dif-accent)",
            "var(--dif-added)",
            "var(--dif-moved-accent)",
            "#D97706",
            "#0D9488",
            "#DB2777",
            "var(--dif-removed)",
            "#6366F1",
        ]

        var svg = "<svg class=\"dif-mermaid-svg\" xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(fmt(w)) \(fmt(h))\" width=\"\(fmt(w))\" height=\"\(fmt(h))\">"
        if let title = chart.title, !title.isEmpty {
            let titleFont = fontCSS(size: 12.5, weight: "600", style: style)
            svg += "<text x=\"\(fmt(pad))\" y=\"\(fmt(pad + 10))\" text-anchor=\"start\" dominant-baseline=\"central\" fill=\"var(--dif-text)\" style=\"\(titleFont)\">\(esc(title))</text>"
        }

        if total > 0 {
            var startRad: Double = -.pi / 2
            for (idx, slice) in validSlices.enumerated() {
                let fraction = slice.value / total
                guard fraction.isFinite, fraction > 0 else { continue }
                let sweep = fraction * (.pi * 2)
                let endRad = startRad + sweep
                let color = sliceColors[idx % sliceColors.count]
                if fraction >= 0.9999 {
                    svg += "<circle cx=\"\(fmt(centerX))\" cy=\"\(fmt(centerY))\" r=\"\(fmt(radius))\" fill=\"\(color)\" stroke=\"var(--dif-panel)\" stroke-width=\"1.5\"/>"
                } else {
                    let x1 = centerX + radius * CGFloat(cos(startRad))
                    let y1 = centerY + radius * CGFloat(sin(startRad))
                    let x2 = centerX + radius * CGFloat(cos(endRad))
                    let y2 = centerY + radius * CGFloat(sin(endRad))
                    let largeArc = sweep > .pi ? 1 : 0
                    let d = "M \(fmt(centerX)) \(fmt(centerY)) L \(fmt(x1)) \(fmt(y1)) A \(fmt(radius)) \(fmt(radius)) 0 \(largeArc) 1 \(fmt(x2)) \(fmt(y2)) Z"
                    svg += "<path d=\"\(d)\" fill=\"\(color)\" stroke=\"var(--dif-panel)\" stroke-width=\"1.5\"/>"
                }
                startRad = endRad
            }
        }

        let legendX = pad + radius * 2 + 28
        let legendTop = pad + titleHeight + 8
        let rowH: CGFloat = 21
        let labelFont = fontCSS(size: 11.5, weight: "500", style: style)
        let valueFont = fontCSS(size: 10.5, weight: "400", style: style, monoFallback: style.fontFamily == nil)
        for (idx, slice) in validSlices.enumerated() {
            let y = legendTop + CGFloat(idx) * rowH
            let color = sliceColors[idx % sliceColors.count]
            let pct = total > 0 ? (slice.value / total) * 100 : 0
            let pctText = chart.showData
                ? String(format: "%.0f%% (%.4g)", pct.isFinite ? pct : 0, slice.value)
                : String(format: "%.0f%%", pct.isFinite ? pct : 0)
            svg += "<rect x=\"\(fmt(legendX))\" y=\"\(fmt(y - 5))\" width=\"10\" height=\"10\" rx=\"2.5\" ry=\"2.5\" fill=\"\(color)\"/>"
            svg += "<text x=\"\(fmt(legendX + 17))\" y=\"\(fmt(y))\" text-anchor=\"start\" dominant-baseline=\"central\" fill=\"var(--dif-text)\" style=\"\(labelFont)\">\(esc(slice.label)) <tspan fill=\"var(--dif-text2)\" style=\"\(valueFont)\">\(esc(pctText))</tspan></text>"
        }

        svg += "</svg>"
        return svg
    }
}


