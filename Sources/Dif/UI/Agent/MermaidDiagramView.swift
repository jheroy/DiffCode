import AppKit
import Foundation
import SwiftUI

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

// MARK: - Pure-Swift Mermaid Parser

enum MermaidDiagramParser {
    /// Parses Mermaid source into a structured diagram model, returning `nil` if empty, incomplete, or unsupported.
    static func parse(_ source: String) -> MermaidDiagram? {
        if case let .parsed(diagram) = inspect(source) {
            return diagram
        }
        return nil
    }

    /// Inspects Mermaid source to distinguish a parsed diagram from an incomplete streaming fence or unsupported type.
    static func inspect(_ source: String) -> MermaidParseStatus {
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
        var subgraphCounter = 0

        func registerNode(_ parsed: MermaidFlowNode) {
            let currentSubgraphID = subgraphStack.last.map { subgraphs[$0].id }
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
                }
                nodeMap[parsed.id] = existing
            } else {
                var inserted = parsed
                if inserted.subgraphID == nil {
                    inserted.subgraphID = currentSubgraphID
                }
                nodeMap[parsed.id] = inserted
                nodeOrder.append(parsed.id)
            }

            // Record node membership in all active nested subgraphs.
            for sgIdx in subgraphStack {
                if !subgraphs[sgIdx].nodeIDs.contains(parsed.id) {
                    subgraphs[sgIdx].nodeIDs.append(parsed.id)
                }
            }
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
                subgraphCounter += 1
                let (sgID, sgTitle) = parseSubgraphHeader(rest, fallbackIndex: subgraphCounter)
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
                        registerNode(node)
                    }
                }
                for (index, op) in chain.operators.enumerated() {
                    let leftNodes = chain.groups[index]
                    let rightNodes = chain.groups[index + 1]
                    for fromNode in leftNodes {
                        for toNode in rightNodes {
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
                if close.count == 2 && line[idx...].hasPrefix(close) {
                    depth -= 1
                    if depth == 0 {
                        let extracted = String(line[contentStart..<idx])
                        cursor = line.index(idx, offsetBy: close.count)
                        return extracted
                    }
                } else if open.count == 2 && line[idx...].hasPrefix(open) {
                    depth += 1
                    idx = line.index(idx, offsetBy: open.count)
                    continue
                } else if close.count == 1 && ch == close.first {
                    depth -= 1
                    if depth == 0 {
                        let extracted = String(line[contentStart..<idx])
                        cursor = line.index(after: idx)
                        return extracted
                    }
                } else if open.count == 1 && ch == open.first {
                    depth += 1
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

        func appendElement(_ el: MermaidSequenceElement) {
            if !blockStack.isEmpty {
                blockStack[blockStack.count - 1].currentElements.append(el)
            } else {
                rootElements.append(el)
            }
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
                    appendElement(.block(kind: finished.kind, label: finished.label, sections: finished.sections))
                }
                continue
            }
            if let (blockKind, label) = parseSequenceBlockStart(trimmed) {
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
                appendElement(.note(position: note.position, participants: ids, text: note.text))
                continue
            }
            if let msg = parseSequenceMessage(trimmed) {
                let fromID = ensureParticipant(msg.from)
                let toID = ensureParticipant(msg.to)
                appendElement(.message(
                    from: fromID,
                    to: toID,
                    text: msg.text,
                    isDashed: msg.isDashed,
                    hasArrow: msg.hasArrow
                ))
                continue
            }
        }

        // Wait for closing `end` when streaming inside alt/opt/loop blocks.
        guard blockStack.isEmpty else { return nil }
        guard !participants.isEmpty && (!rootElements.isEmpty || participants.count >= 1 && !lines.isEmpty && hasExplicitParticipantsOrMessages(participants: participants, elements: rootElements)) else {
            return nil
        }

        return MermaidSequenceDiagram(
            title: title,
            autonumber: autonumber,
            participants: participants,
            elements: rootElements
        )
    }

    private static func hasExplicitParticipantsOrMessages(
        participants: [MermaidSequenceParticipant],
        elements: [MermaidSequenceElement]
    ) -> Bool {
        !elements.isEmpty || !participants.isEmpty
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

        func ensureStateNode(_ id: String, label: String? = nil, isStart: Bool = false, isEnd: Bool = false) {
            if var existing = nodeMap[id] {
                if let label, !label.isEmpty {
                    existing.label = label
                }
                nodeMap[id] = existing
            } else {
                let shape: MermaidNodeShape = (isStart || isEnd) ? .circle : .rounded
                nodeMap[id] = MermaidFlowNode(
                    id: id,
                    label: label ?? id,
                    shape: shape,
                    subgraphID: compositeStack.last?.id,
                    isStartTerminal: isStart,
                    isEndTerminal: isEnd
                )
                nodeOrder.append(id)
            }
            for idx in compositeStack.indices {
                if !compositeStack[idx].nodeIDs.contains(id) {
                    compositeStack[idx].nodeIDs.append(id)
                }
            }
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
                    let head = String(rest.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                    let (id, label) = parseStateAlias(head)
                    compositeStack.append((id: id, title: label, nodeIDs: []))
                    continue
                }
                if let asRange = rest.range(of: " as ", options: [.caseInsensitive]) {
                    let display = normalizeLabel(String(rest[..<asRange.lowerBound]))
                    let id = String(rest[asRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !id.isEmpty {
                        ensureStateNode(id, label: display)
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
                let fromID = leftRaw == "[*]" ? "__start__" : leftRaw
                let toID = rightRaw == "[*]" ? "__end__" : rightRaw
                ensureStateNode(fromID, label: leftRaw == "[*]" ? "" : nil, isStart: leftRaw == "[*]")
                ensureStateNode(toID, label: rightRaw == "[*]" ? "" : nil, isEnd: rightRaw == "[*]")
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
        guard !classOrder.isEmpty else { return nil }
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
        guard !entityOrder.isEmpty else { return nil }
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
                if !cleanLabel.isEmpty, let value = Double(rawVal), value > 0 {
                    slices.append(MermaidPieSlice(label: cleanLabel, value: value))
                }
            }
        }

        guard !slices.isEmpty else { return nil }
        return MermaidPieChart(title: title, showData: showData, slices: slices)
    }
}

// MARK: - Graph Layout Engine (Flowchart / State / Class / ER)

private struct GraphBoxNode {
    var id: String
    var title: String
    var subtitleLines: [String]
    var shape: MermaidNodeShape
    var isStartTerminal: Bool
    var isEndTerminal: Bool
    var size: CGSize
    var frame: CGRect = .zero
    var layer: Int = 0
}

private struct GraphBoxEdge {
    var from: String
    var to: String
    var label: String?
    var style: MermaidEdgeStyle
    var hasArrow: Bool
}

private struct GraphBoxSubgraph {
    var id: String
    var title: String
    var nodeIDs: [String]
    var frame: CGRect = .zero
}

private struct GraphLayoutResult {
    var nodes: [GraphBoxNode]
    var nodeIndex: [String: Int]
    var edges: [GraphBoxEdge]
    var subgraphs: [GraphBoxSubgraph]
    var canvasSize: CGSize
    var direction: MermaidFlowDirection
}

private enum MermaidGraphLayoutEngine {
    static func layoutFlowchart(_ flowchart: MermaidFlowchart, fontSize: CGFloat) -> GraphLayoutResult {
        let nodes: [GraphBoxNode] = flowchart.nodes.map { node in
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
            let size = measureSimpleNode(label: node.label, shape: node.shape, fontSize: fontSize)
            return GraphBoxNode(
                id: node.id,
                title: node.label,
                subtitleLines: [],
                shape: node.shape,
                isStartTerminal: false,
                isEndTerminal: false,
                size: size
            )
        }
        let edges = flowchart.edges.map {
            GraphBoxEdge(from: $0.from, to: $0.to, label: $0.label, style: $0.style, hasArrow: $0.hasArrow)
        }
        let subgraphs = flowchart.subgraphs.map {
            GraphBoxSubgraph(id: $0.id, title: $0.title, nodeIDs: $0.nodeIDs)
        }
        return runLayeredLayout(nodes: nodes, edges: edges, subgraphs: subgraphs, direction: flowchart.direction, fontSize: fontSize)
    }

    static func layoutClassDiagram(_ diagram: MermaidClassDiagram, fontSize: CGFloat) -> GraphLayoutResult {
        let nodes: [GraphBoxNode] = diagram.classes.map { cls in
            let headerTitle = cls.stereotype.map { "\($0)\n\(cls.displayName)" } ?? cls.displayName
            let size = measureCompartmentNode(title: headerTitle, lines: cls.members, fontSize: fontSize)
            return GraphBoxNode(
                id: cls.id,
                title: headerTitle,
                subtitleLines: cls.members,
                shape: .rect,
                isStartTerminal: false,
                isEndTerminal: false,
                size: size
            )
        }
        let edges = diagram.relations.map { rel in
            let style: MermaidEdgeStyle = (rel.kind == .dependency || rel.kind == .realization) ? .dashed : .solid
            let hasArrow = rel.kind != .link
            return GraphBoxEdge(from: rel.from, to: rel.to, label: rel.label, style: style, hasArrow: hasArrow)
        }
        return runLayeredLayout(nodes: nodes, edges: edges, subgraphs: [], direction: .td, fontSize: fontSize)
    }

    static func layoutERDiagram(_ diagram: MermaidERDiagram, fontSize: CGFloat) -> GraphLayoutResult {
        let nodes: [GraphBoxNode] = diagram.entities.map { entity in
            let attrLines = entity.attributes.map { attr in
                if let key = attr.key {
                    return "\(key)  \(attr.type) \(attr.name)"
                }
                return "\(attr.type) \(attr.name)"
            }
            let size = measureCompartmentNode(title: entity.name, lines: attrLines, fontSize: fontSize)
            return GraphBoxNode(
                id: entity.name,
                title: entity.name,
                subtitleLines: attrLines,
                shape: .rect,
                isStartTerminal: false,
                isEndTerminal: false,
                size: size
            )
        }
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
        return runLayeredLayout(nodes: nodes, edges: edges, subgraphs: [], direction: .lr, fontSize: fontSize)
    }

    // MARK: - Measurement

    private static func measureSimpleNode(label: String, shape: MermaidNodeShape, fontSize: CGFloat) -> CGSize {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        let lines = wrapText(label, font: font, maxWidth: 168)
        let lineHeight = ceil(font.ascender - font.descender + font.leading + 2)
        var maxLineWidth: CGFloat = 0
        for line in lines {
            let w = (line as NSString).size(withAttributes: [.font: font]).width
            maxLineWidth = max(maxLineWidth, w)
        }
        let textW = max(28, ceil(maxLineWidth))
        let textH = max(lineHeight, CGFloat(lines.count) * lineHeight)

        switch shape {
        case .rect, .rounded:
            return CGSize(width: max(68, textW + 26), height: max(34, textH + 16))
        case .stadium:
            return CGSize(width: max(76, textW + 34), height: max(34, textH + 16))
        case .database:
            return CGSize(width: max(78, textW + 28), height: max(46, textH + 26))
        case .diamond:
            return CGSize(width: max(84, textW * 1.45 + 32), height: max(54, textH * 1.6 + 24))
        case .circle:
            let diameter = max(46, max(textW, textH) + 24)
            return CGSize(width: diameter, height: diameter)
        }
    }

    private static func measureCompartmentNode(title: String, lines: [String], fontSize: CGFloat) -> CGSize {
        let titleFont = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let bodyFont = NSFont.monospacedSystemFont(ofSize: max(10, fontSize - 1.5), weight: .regular)
        var maxW: CGFloat = 0
        let titleLines = title.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for tl in titleLines {
            maxW = max(maxW, (tl as NSString).size(withAttributes: [.font: titleFont]).width)
        }
        for line in lines {
            maxW = max(maxW, (line as NSString).size(withAttributes: [.font: bodyFont]).width)
        }
        let titleH = CGFloat(max(1, titleLines.count)) * ceil(titleFont.ascender - titleFont.descender + 4) + 12
        let bodyH = lines.isEmpty ? 0 : (CGFloat(lines.count) * ceil(bodyFont.ascender - bodyFont.descender + 4) + 12)
        return CGSize(width: max(120, ceil(maxW) + 26), height: max(38, titleH + bodyH))
    }

    static func wrapText(_ text: String, font: NSFont, maxWidth: CGFloat) -> [String] {
        var result: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if (line as NSString).size(withAttributes: [.font: font]).width <= maxWidth {
                result.append(line)
                continue
            }
            // Wrap by words if spaces exist, else character-by-character (ideal for CJK).
            var current = ""
            for ch in line {
                let candidate = current + String(ch)
                if !current.isEmpty && (candidate as NSString).size(withAttributes: [.font: font]).width > maxWidth {
                    result.append(current)
                    current = String(ch)
                } else {
                    current = candidate
                }
            }
            if !current.isEmpty { result.append(current) }
        }
        return result.isEmpty ? [""] : result
    }

    // MARK: - Cycle-Safe Topological Rank & Barycenter Ordering

    private static func runLayeredLayout(
        nodes inputNodes: [GraphBoxNode],
        edges: [GraphBoxEdge],
        subgraphs inputSubgraphs: [GraphBoxSubgraph],
        direction: MermaidFlowDirection,
        fontSize: CGFloat
    ) -> GraphLayoutResult {
        var nodes = inputNodes
        var nodeIndex: [String: Int] = [:]
        for (i, n) in nodes.enumerated() {
            nodeIndex[n.id] = i
        }

        // Build adjacency & break cycles safely via DFS back-edge removal.
        var outgoing: [Int: [Int]] = [:]
        var incoming: [Int: [Int]] = [:]
        for edge in edges {
            guard let u = nodeIndex[edge.from], let v = nodeIndex[edge.to], u != v else { continue }
            outgoing[u, default: []].append(v)
        }

        var state = Array(repeating: 0, count: nodes.count) // 0=unvisited, 1=visiting, 2=done
        var dagOutgoing: [Int: [Int]] = [:]

        func dfs(_ u: Int) {
            state[u] = 1
            for v in outgoing[u] ?? [] {
                if state[v] == 0 {
                    dagOutgoing[u, default: []].append(v)
                    incoming[v, default: []].append(u)
                    dfs(v)
                } else if state[v] == 2 {
                    dagOutgoing[u, default: []].append(v)
                    incoming[v, default: []].append(u)
                }
                // state[v] == 1 is a back-edge -> skip for ranking to keep DAG cycle-safe.
            }
            state[u] = 2
        }

        for i in nodes.indices where state[i] == 0 {
            dfs(i)
        }

        // Longest-path rank assignment on DAG.
        var rankMemo = Array(repeating: -1, count: nodes.count)
        func longestRank(_ u: Int) -> Int {
            if rankMemo[u] >= 0 { return rankMemo[u] }
            let preds = incoming[u] ?? []
            let rank = preds.isEmpty ? 0 : (preds.map { longestRank($0) + 1 }.max() ?? 0)
            rankMemo[u] = rank
            return rank
        }
        for i in nodes.indices {
            nodes[i].layer = longestRank(i)
        }

        let maxLayer = nodes.map(\.layer).max() ?? 0
        var layers: [[Int]] = Array(repeating: [], count: maxLayer + 1)
        for i in nodes.indices {
            layers[nodes[i].layer].append(i)
        }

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

        let hasSubgraphs = !inputSubgraphs.isEmpty
        let outerPad: CGFloat = hasSubgraphs ? 36 : 22
        let layerGap: CGFloat = edges.contains(where: { !($0.label ?? "").isEmpty }) ? 64 : 46
        let siblingGap: CGFloat = 28

        // Measure each layer's primary thickness and total cross-axis span.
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

        let maxCrossSpan = max(layerCrossSpan.max() ?? 120, 120)
        let totalPrimarySpan = layerThickness.reduce(0, +) + CGFloat(max(0, orderedLayerIndices.count - 1)) * layerGap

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
            primaryCursor += thick + layerGap
        }

        // Compute subgraph bounding frames around member nodes.
        var subgraphs = inputSubgraphs
        let sgPadX: CGFloat = 16
        let sgPadTop: CGFloat = 28
        let sgPadBottom: CGFloat = 14
        for idx in subgraphs.indices.reversed() {
            var unionRect: CGRect? = nil
            for nodeID in subgraphs[idx].nodeIDs {
                if let nIdx = nodeIndex[nodeID] {
                    unionRect = unionRect.map { $0.union(nodes[nIdx].frame) } ?? nodes[nIdx].frame
                }
            }
            if let rect = unionRect {
                subgraphs[idx].frame = CGRect(
                    x: rect.minX - sgPadX,
                    y: rect.minY - sgPadTop,
                    width: rect.width + sgPadX * 2,
                    height: rect.height + sgPadTop + sgPadBottom
                )
            }
        }

        // Normalize canvas bounds so nothing clips at negative/outer edges (e.g. subgraphs or back-edge arcs).
        let extraRightOrBottom: CGFloat = edges.contains(where: {
            guard let u = nodeIndex[$0.from], let v = nodeIndex[$0.to] else { return false }
            return nodes[v].layer <= nodes[u].layer
        }) ? 32 : 0

        let totalW = (direction.isHorizontal ? totalPrimarySpan : maxCrossSpan) + outerPad * 2 + (direction.isHorizontal ? 0 : extraRightOrBottom)
        let totalH = (direction.isHorizontal ? maxCrossSpan : totalPrimarySpan) + outerPad * 2 + (direction.isHorizontal ? extraRightOrBottom : 0)

        return GraphLayoutResult(
            nodes: nodes,
            nodeIndex: nodeIndex,
            edges: edges,
            subgraphs: subgraphs,
            canvasSize: CGSize(width: max(220, ceil(totalW)), height: max(120, ceil(totalH))),
            direction: direction
        )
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

    @ViewBuilder
    var body: some View {
        if let graphLayout = Self.graphLayout(for: diagram) {
            MermaidGraphCanvasView(layout: graphLayout, zoomScale: zoomScale)
        } else {
            switch diagram {
            case .sequence(let sequence):
                MermaidSequenceCanvasView(diagram: sequence, zoomScale: zoomScale)
            case .pie(let pie):
                MermaidPieCanvasView(chart: pie, zoomScale: zoomScale)
            case .flowchart, .state, .classDiagram, .erDiagram:
                EmptyView()
            }
        }
    }

    private static func graphLayout(for diagram: MermaidDiagram) -> GraphLayoutResult? {
        switch diagram {
        case .flowchart(let flowchart):
            return MermaidGraphLayoutEngine.layoutFlowchart(flowchart, fontSize: 12)
        case .state(let stateDiagram):
            return MermaidGraphLayoutEngine.layoutFlowchart(stateDiagram.flowchart, fontSize: 12)
        case .classDiagram(let classDiagram):
            return MermaidGraphLayoutEngine.layoutClassDiagram(classDiagram, fontSize: 11.5)
        case .erDiagram(let erDiagram):
            return MermaidGraphLayoutEngine.layoutERDiagram(erDiagram, fontSize: 11.5)
        case .sequence, .pie:
            return nil
        }
    }

    static func preferredContentSize(for diagram: MermaidDiagram, zoomScale: CGFloat = 1.0) -> CGSize {
        if let graphLayout = graphLayout(for: diagram) {
            return CGSize(
                width: ceil(graphLayout.canvasSize.width * zoomScale),
                height: ceil(graphLayout.canvasSize.height * zoomScale)
            )
        }
        switch diagram {
        case .sequence(let sequence):
            let computed = MermaidSequenceCanvasView.computeLayout(for: sequence)
            return CGSize(
                width: ceil(computed.size.width * zoomScale),
                height: ceil(computed.size.height * zoomScale)
            )
        case .pie(let pie):
            return MermaidPieCanvasView.preferredSize(for: pie, zoomScale: zoomScale)
        case .flowchart, .state, .classDiagram, .erDiagram:
            return .zero
        }
    }

    /// Converts overflowing horizontal flowcharts/state diagrams (`LR`/`RL`) into vertical (`TD`/`BT`)
    /// so inline diagrams fit constrained chat widths cleanly instead of clipping horizontally.
    static func responsiveDiagram(for diagram: MermaidDiagram, availableWidth: CGFloat?) -> MermaidDiagram {
        guard let availableWidth, availableWidth > 60 else { return diagram }
        switch diagram {
        case .flowchart(var fc) where fc.direction.isHorizontal:
            let naturalWidth = preferredContentSize(for: diagram, zoomScale: 1.0).width
            if naturalWidth + 24 > availableWidth {
                fc.direction = (fc.direction == .rl) ? .bt : .td
                return .flowchart(fc)
            }
            return diagram
        case .state(var sd) where sd.flowchart.direction.isHorizontal:
            let naturalWidth = preferredContentSize(for: diagram, zoomScale: 1.0).width
            if naturalWidth + 24 > availableWidth {
                sd.flowchart.direction = (sd.flowchart.direction == .rl) ? .bt : .td
                return .state(sd)
            }
            return diagram
        default:
            return diagram
        }
    }
}

// MARK: - Flowchart / State / Class / ER Canvas

private struct MermaidGraphCanvasView: View {
    let layout: GraphLayoutResult
    let zoomScale: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let scaledSize = CGSize(
            width: ceil(layout.canvasSize.width * zoomScale),
            height: ceil(layout.canvasSize.height * zoomScale)
        )

        Canvas { context, _ in
            _ = colorScheme
            context.scaleBy(x: zoomScale, y: zoomScale)

            // 1. Subgraph containers
            for sg in layout.subgraphs where !sg.frame.isEmpty {
                let sgPath = Path(roundedRect: sg.frame, cornerRadius: 9)
                context.fill(sgPath, with: .color(Color.difChip.opacity(0.38)))
                context.stroke(
                    sgPath,
                    with: .color(Color.difAccent.opacity(0.45)),
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                )
                let titleText = Text(sg.title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.difText2)
                context.draw(
                    titleText,
                    at: CGPoint(x: sg.frame.minX + 10, y: sg.frame.minY + 13),
                    anchor: .leading
                )
            }

            // 2. Edges & Arrowheads
            var labelBadges: [(point: CGPoint, text: String)] = []
            for (edgeIdx, edge) in layout.edges.enumerated() {
                guard let uIdx = layout.nodeIndex[edge.from],
                      let vIdx = layout.nodeIndex[edge.to] else { continue }
                let fromFrame = layout.nodes[uIdx].frame
                let toFrame = layout.nodes[vIdx].frame

                let geometry = buildEdgeGeometry(
                    from: fromFrame,
                    to: toFrame,
                    isSelfLoop: uIdx == vIdx,
                    isBackEdge: layout.nodes[vIdx].layer <= layout.nodes[uIdx].layer && uIdx != vIdx,
                    offsetIndex: edgeIdx
                )

                let lineWidth: CGFloat = edge.style == .thick ? 2.4 : 1.35
                let strokeStyle = edge.style == .dashed
                    ? StrokeStyle(lineWidth: lineWidth, lineCap: .round, dash: [5, 4])
                    : StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                let strokeColor = edge.style == .thick ? Color.difAccent.opacity(0.85) : Color.difText2.opacity(0.72)

                context.stroke(geometry.path, with: .color(strokeColor), style: strokeStyle)

                if edge.hasArrow {
                    drawArrowhead(
                        in: &context,
                        tip: geometry.endPoint,
                        fromTangent: geometry.endTangent,
                        color: strokeColor
                    )
                }

                if let label = edge.label, !label.isEmpty {
                    labelBadges.append((geometry.midPoint, label))
                }
            }

            // 3. Edge Label Pills (drawn above lines)
            for badge in labelBadges {
                let text = Text(badge.text)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.difText)
                let resolved = context.resolve(text)
                let measured = resolved.measure(in: CGSize(width: 140, height: 48))
                let pillRect = CGRect(
                    x: badge.point.x - measured.width * 0.5 - 6,
                    y: badge.point.y - measured.height * 0.5 - 2.5,
                    width: measured.width + 12,
                    height: measured.height + 5
                )
                let pillPath = Path(roundedRect: pillRect, cornerRadius: 5)
                context.fill(pillPath, with: .color(Color.difPanel))
                context.stroke(pillPath, with: .color(Color.difHairline), lineWidth: 0.85)
                context.draw(resolved, at: badge.point, anchor: .center)
            }

            // 4. Nodes
            for node in layout.nodes {
                drawNode(node, in: &context)
            }
        }
        .frame(width: scaledSize.width, height: scaledSize.height)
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

        if node.subtitleLines.isEmpty {
            let font = NSFont.systemFont(ofSize: 12, weight: .medium)
            let maxW = node.shape == .diamond ? node.frame.width * 0.62 : node.frame.width - 14
            let wrapped = MermaidGraphLayoutEngine.wrapText(node.title, font: font, maxWidth: max(28, maxW)).joined(separator: "\n")
            let text = Text(wrapped)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.difText)
            let centerY = node.shape == .database ? node.frame.midY + 4 : node.frame.midY
            context.draw(text, at: CGPoint(x: node.frame.midX, y: centerY), anchor: .center)
        } else {
            // Class / ER compartment node
            let titleLines = node.title.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let headerHeight = CGFloat(max(1, titleLines.count)) * 16 + 10
            let headerRect = CGRect(x: node.frame.minX, y: node.frame.minY, width: node.frame.width, height: headerHeight)
            let headerFill = Path(roundedRect: headerRect, cornerRadius: 4)
            context.fill(headerFill, with: .color(Color.difChip.opacity(0.65)))

            let titleText = Text(node.title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.difText)
            context.draw(titleText, at: CGPoint(x: headerRect.midX, y: headerRect.midY), anchor: .center)

            var sep = Path()
            sep.move(to: CGPoint(x: node.frame.minX, y: headerRect.maxY))
            sep.addLine(to: CGPoint(x: node.frame.maxX, y: headerRect.maxY))
            context.stroke(sep, with: .color(Color.difHairline), lineWidth: 0.9)

            let bodyStr = node.subtitleLines.joined(separator: "\n")
            let bodyText = Text(bodyStr)
                .font(.system(size: 10, weight: .regular, design: .monospaced))
                .foregroundStyle(Color.difText2)
            context.draw(
                bodyText,
                at: CGPoint(x: node.frame.minX + 9, y: headerRect.maxY + 6),
                anchor: .topLeading
            )
        }
    }

    private struct EdgeGeometry {
        var path: Path
        var midPoint: CGPoint
        var endPoint: CGPoint
        var endTangent: CGPoint
    }

    private func buildEdgeGeometry(
        from: CGRect,
        to: CGRect,
        isSelfLoop: Bool,
        isBackEdge: Bool,
        offsetIndex: Int
    ) -> EdgeGeometry {
        if isSelfLoop {
            let start = CGPoint(x: from.maxX, y: from.midY - 6)
            let end = CGPoint(x: from.maxX, y: from.midY + 6)
            let c1 = CGPoint(x: from.maxX + 34, y: from.midY - 20)
            let c2 = CGPoint(x: from.maxX + 34, y: from.midY + 20)
            var p = Path()
            p.move(to: start)
            p.addCurve(to: end, control1: c1, control2: c2)
            let mid = cubicPoint(p0: start, c1: c1, c2: c2, p3: end, t: 0.5)
            return EdgeGeometry(path: p, midPoint: mid, endPoint: end, endTangent: CGPoint(x: -1, y: 0))
        }

        if isBackEdge {
            let arcOffset = 26 + CGFloat(offsetIndex % 3) * 12
            if layout.direction.isHorizontal {
                let start = CGPoint(x: from.midX, y: from.maxY)
                let end = CGPoint(x: to.midX, y: to.maxY)
                let dropY = max(from.maxY, to.maxY) + arcOffset
                let c1 = CGPoint(x: start.x, y: dropY)
                let c2 = CGPoint(x: end.x, y: dropY)
                var p = Path()
                p.move(to: start)
                p.addCurve(to: end, control1: c1, control2: c2)
                let mid = cubicPoint(p0: start, c1: c1, c2: c2, p3: end, t: 0.5)
                return EdgeGeometry(path: p, midPoint: mid, endPoint: end, endTangent: CGPoint(x: 0, y: -1))
            } else {
                let start = CGPoint(x: from.maxX, y: from.midY)
                let end = CGPoint(x: to.maxX, y: to.midY)
                let rightX = max(from.maxX, to.maxX) + arcOffset
                let c1 = CGPoint(x: rightX, y: start.y)
                let c2 = CGPoint(x: rightX, y: end.y)
                var p = Path()
                p.move(to: start)
                p.addCurve(to: end, control1: c1, control2: c2)
                let mid = cubicPoint(p0: start, c1: c1, c2: c2, p3: end, t: 0.5)
                return EdgeGeometry(path: p, midPoint: mid, endPoint: end, endTangent: CGPoint(x: -1, y: 0))
            }
        }

        let start: CGPoint
        let end: CGPoint
        let c1: CGPoint
        let c2: CGPoint

        if layout.direction.isHorizontal {
            let forward = to.midX >= from.midX
            start = CGPoint(x: forward ? from.maxX : from.minX, y: from.midY)
            end = CGPoint(x: forward ? to.minX : to.maxX, y: to.midY)
            let dx = (end.x - start.x) * 0.45
            c1 = CGPoint(x: start.x + dx, y: start.y)
            c2 = CGPoint(x: end.x - dx, y: end.y)
        } else {
            let downward = to.midY >= from.midY
            start = CGPoint(x: from.midX, y: downward ? from.maxY : from.minY)
            end = CGPoint(x: to.midX, y: downward ? to.minY : to.maxY)
            let dy = (end.y - start.y) * 0.45
            c1 = CGPoint(x: start.x, y: start.y + dy)
            c2 = CGPoint(x: end.x, y: end.y - dy)
        }

        var path = Path()
        path.move(to: start)
        path.addCurve(to: end, control1: c1, control2: c2)
        let mid = cubicPoint(p0: start, c1: c1, c2: c2, p3: end, t: 0.5)
        let tangent = CGPoint(x: end.x - c2.x, y: end.y - c2.y)
        let fallbackTangent = CGPoint(x: end.x - start.x, y: end.y - start.y)
        let resolvedTangent = (hypot(tangent.x, tangent.y) > 0.01) ? tangent : fallbackTangent
        return EdgeGeometry(path: path, midPoint: mid, endPoint: end, endTangent: resolvedTangent)
    }

    private func cubicPoint(p0: CGPoint, c1: CGPoint, c2: CGPoint, p3: CGPoint, t: CGFloat) -> CGPoint {
        let mt = 1 - t
        let mt2 = mt * mt
        let t2 = t * t
        let x = mt2 * mt * p0.x + 3 * mt2 * t * c1.x + 3 * mt * t2 * c2.x + t2 * t * p3.x
        let y = mt2 * mt * p0.y + 3 * mt2 * t * c1.y + 3 * mt * t2 * c2.y + t2 * t * p3.y
        return CGPoint(x: x, y: y)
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

fileprivate struct MermaidSequenceCanvasView: View {
    let diagram: MermaidSequenceDiagram
    let zoomScale: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    fileprivate struct FlattenedRow {
        enum Kind {
            case message(number: Int?, fromIdx: Int, toIdx: Int, text: String, isDashed: Bool, hasArrow: Bool)
            case note(position: MermaidNotePosition, participantIndices: [Int], text: String)
        }
        var kind: Kind
        var y: CGFloat
        var height: CGFloat
    }

    fileprivate struct BlockFrame {
        var kind: MermaidSequenceBlockKind
        var label: String
        var rect: CGRect
        var dividerYs: [(y: CGFloat, label: String?)]
    }

    var body: some View {
        let computed = Self.computeLayout(for: diagram)
        let scaledSize = CGSize(
            width: ceil(computed.size.width * zoomScale),
            height: ceil(computed.size.height * zoomScale)
        )

        Canvas { context, _ in
            _ = colorScheme
            context.scaleBy(x: zoomScale, y: zoomScale)

            // 1. Optional diagram title
            if let title = diagram.title, !title.isEmpty {
                let t = Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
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
                    .font(.system(size: 10, weight: .semibold))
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
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.difText2)
                        context.draw(txt, at: CGPoint(x: block.rect.minX + 8, y: div.y + 10), anchor: .leading)
                    }
                }
            }

            // 4. Participant header & footer boxes
            for (idx, participant) in diagram.participants.enumerated() {
                let x = computed.columnXs[idx]
                let w = computed.columnWidths[idx]
                drawParticipantBox(
                    participant,
                    rect: CGRect(x: x - w * 0.5, y: computed.headerTopY, width: w, height: 34),
                    in: &context
                )
                drawParticipantBox(
                    participant,
                    rect: CGRect(x: x - w * 0.5, y: computed.footerTopY, width: w, height: 30),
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
                        let yTop = row.y + 16
                        let yBot = row.y + 34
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
                            let t = Text(labelStr)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.difText)
                            context.draw(t, at: CGPoint(x: x1 + 42, y: (yTop + yBot) * 0.5), anchor: .leading)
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
                            let t = Text(labelStr)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.difText)
                            let midX = (x1 + x2) * 0.5
                            context.draw(t, at: CGPoint(x: midX, y: arrowY - 11), anchor: .center)
                        }
                    }

                case let .note(position, pIndices, text):
                    let xs = pIndices.map { computed.columnXs[$0] }
                    let minX = xs.min() ?? 60
                    let maxX = xs.max() ?? 60
                    let boxW: CGFloat = max(110, (maxX - minX) + (pIndices.count > 1 ? 48 : 110))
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
                    let noteText = Text(text)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.difText2)
                    context.draw(noteText, at: CGPoint(x: noteRect.midX, y: noteRect.midY), anchor: .center)
                }
            }
        }
        .frame(width: scaledSize.width, height: scaledSize.height)
    }

    private func drawParticipantBox(_ p: MermaidSequenceParticipant, rect: CGRect, in context: inout GraphicsContext) {
        let path = Path(roundedRect: rect, cornerRadius: 6)
        context.fill(path, with: .color(Color.difPanel))
        context.stroke(path, with: .color(p.isActor ? Color.difAccent : Color.difHairline), lineWidth: 1.15)
        let title = p.isActor ? "◉ \(p.alias)" : p.alias
        let t = Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Color.difText)
        context.draw(t, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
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

    fileprivate struct LayoutData {
        var columnXs: [CGFloat]
        var columnWidths: [CGFloat]
        var headerTopY: CGFloat
        var headerBottomY: CGFloat
        var footerTopY: CGFloat
        var rows: [FlattenedRow]
        var blocks: [BlockFrame]
        var size: CGSize
    }

    static func computeLayout(for diagram: MermaidSequenceDiagram) -> LayoutData {
        let pIndex = Dictionary(uniqueKeysWithValues: diagram.participants.enumerated().map { ($1.id, $0) })
        let titleFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let msgFont = NSFont.systemFont(ofSize: 11, weight: .medium)

        let colWidths: [CGFloat] = diagram.participants.map { p in
            let title = p.isActor ? "◉ \(p.alias)" : p.alias
            let w = (title as NSString).size(withAttributes: [.font: titleFont]).width
            return max(84, ceil(w) + 24)
        }

        // Compute minimum gap between adjacent columns based on message label widths.
        let count = diagram.participants.count
        var gapAfter = Array(repeating: CGFloat(130), count: max(1, count))
        func scanMessageWidths(_ elements: [MermaidSequenceElement]) {
            for el in elements {
                switch el {
                case let .message(from, to, text, _, _):
                    if let i = pIndex[from], let j = pIndex[to], i != j {
                        let low = min(i, j)
                        let high = max(i, j)
                        let textW = (text as NSString).size(withAttributes: [.font: msgFont]).width + 36
                        let perSpan = ceil(textW / CGFloat(high - low))
                        for c in low..<high {
                            gapAfter[c] = max(gapAfter[c], perSpan)
                        }
                    }
                case let .block(_, _, sections):
                    for sec in sections { scanMessageWidths(sec.elements) }
                case .note:
                    break
                }
            }
        }
        scanMessageWidths(diagram.elements)

        var colXs: [CGFloat] = []
        var xCursor: CGFloat = 24 + (colWidths.first ?? 84) * 0.5
        for idx in diagram.participants.indices {
            colXs.append(xCursor)
            if idx + 1 < diagram.participants.count {
                let minColSep = (colWidths[idx] + colWidths[idx + 1]) * 0.5 + 24
                xCursor += max(minColSep, gapAfter[idx])
            }
        }
        let maxX = (colXs.last ?? 100) + (colWidths.last ?? 84) * 0.5 + 28

        let hasTitle = !(diagram.title ?? "").isEmpty
        let headerTopY: CGFloat = hasTitle ? 34 : 16
        let headerBottomY = headerTopY + 34
        var yCursor = headerBottomY + 18
        var msgNum = 0
        var rows: [FlattenedRow] = []
        var blocks: [BlockFrame] = []

        func walk(_ elements: [MermaidSequenceElement], depth: Int) -> (minX: CGFloat, maxX: CGFloat) {
            var spanMinX = maxX
            var spanMaxX: CGFloat = 0

            for el in elements {
                switch el {
                case let .message(from, to, text, isDashed, hasArrow):
                    msgNum += 1
                    let fromIdx = pIndex[from] ?? 0
                    let toIdx = pIndex[to] ?? 0
                    let rowH: CGFloat = fromIdx == toIdx ? 46 : 38
                    rows.append(FlattenedRow(
                        kind: .message(
                            number: diagram.autonumber ? msgNum : nil,
                            fromIdx: fromIdx,
                            toIdx: toIdx,
                            text: text,
                            isDashed: isDashed,
                            hasArrow: hasArrow
                        ),
                        y: yCursor,
                        height: rowH
                    ))
                    spanMinX = min(spanMinX, colXs[min(fromIdx, toIdx)] - 48)
                    spanMaxX = max(spanMaxX, colXs[max(fromIdx, toIdx)] + (fromIdx == toIdx ? 120 : 48))
                    yCursor += rowH

                case let .note(position, participants, text):
                    let indices = participants.compactMap { pIndex[$0] }
                    let rowH: CGFloat = 34
                    rows.append(FlattenedRow(
                        kind: .note(position: position, participantIndices: indices, text: text),
                        y: yCursor,
                        height: rowH
                    ))
                    for i in indices {
                        spanMinX = min(spanMinX, colXs[i] - 70)
                        spanMaxX = max(spanMaxX, colXs[i] + 70)
                    }
                    yCursor += rowH

                case let .block(kind, label, sections):
                    let blockTopY = yCursor
                    yCursor += 24 // space for block header tab
                    var dividers: [(y: CGFloat, label: String?)] = []
                    var innerMinX = maxX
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
                    let left = max(12, min(innerMinX, (colXs.first ?? 60) - 36) - CGFloat(depth) * 6)
                    let right = min(maxX - 12, max(innerMaxX, (colXs.last ?? 180) + 36) + CGFloat(depth) * 6)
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
        let totalHeight = footerTopY + 46

        return LayoutData(
            columnXs: colXs,
            columnWidths: colWidths,
            headerTopY: headerTopY,
            headerBottomY: headerBottomY,
            footerTopY: footerTopY,
            rows: rows,
            blocks: blocks,
            size: CGSize(width: max(280, ceil(maxX)), height: max(160, ceil(totalHeight)))
        )
    }
}

// MARK: - Pie Chart Canvas

fileprivate struct MermaidPieCanvasView: View {
    let chart: MermaidPieChart
    let zoomScale: CGFloat

    @Environment(\.colorScheme) private var colorScheme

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

    static func preferredSize(for chart: MermaidPieChart, zoomScale: CGFloat = 1.0) -> CGSize {
        let diameter = Metrics.radius * 2 * zoomScale
        let canvasSide = diameter + Metrics.canvasPad
        let legendWidth = chart.slices.isEmpty
            ? Metrics.legendMinWidth * zoomScale
            : Metrics.legendMaxWidth * zoomScale
        let hStackWidth = canvasSide + Metrics.hSpacing * zoomScale + legendWidth

        var titleWidth: CGFloat = 0
        var titleHeight: CGFloat = 0
        if let title = chart.title, !title.isEmpty {
            let titleFont = NSFont.systemFont(ofSize: Metrics.titleFontSize * zoomScale, weight: .semibold)
            titleWidth = ceil((title as NSString).size(withAttributes: [.font: titleFont]).width)
            titleHeight = ceil(titleFont.ascender - titleFont.descender + titleFont.leading + 2) + Metrics.vSpacing * zoomScale
        }

        let rowFont = NSFont.systemFont(ofSize: Metrics.labelFontSize * zoomScale, weight: .medium)
        let rowHeight = max(Metrics.swatchSize * zoomScale, ceil(rowFont.ascender - rowFont.descender + rowFont.leading + 2))
        let legendHeight: CGFloat = chart.slices.isEmpty
            ? 0
            : CGFloat(chart.slices.count) * rowHeight + CGFloat(max(0, chart.slices.count - 1)) * (Metrics.legendRowSpacing * zoomScale)

        let contentWidth = max(hStackWidth, titleWidth)
        let contentHeight = titleHeight + max(canvasSide, legendHeight)
        return CGSize(
            width: ceil(contentWidth + Metrics.outerPadding * 2 * zoomScale),
            height: ceil(contentHeight + Metrics.outerPadding * 2 * zoomScale)
        )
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
        let total = chart.slices.reduce(0) { $0 + $1.value }
        let radius: CGFloat = Metrics.radius * zoomScale
        let diameter = radius * 2
        let legendWidth: CGFloat = Metrics.legendMaxWidth * zoomScale

        VStack(alignment: .leading, spacing: Metrics.vSpacing * zoomScale) {
            if let title = chart.title, !title.isEmpty {
                Text(title)
                    .font(.ui(size: Metrics.titleFontSize * zoomScale, weight: .semibold))
                    .foregroundStyle(Color.difText)
            }

            HStack(alignment: .center, spacing: Metrics.hSpacing * zoomScale) {
                Canvas { context, size in
                    _ = colorScheme
                    let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                    var startAngle = Angle.degrees(-90)

                    for (index, slice) in chart.slices.enumerated() {
                        let fraction = total > 0 ? slice.value / total : 0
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

                VStack(alignment: .leading, spacing: Metrics.legendRowSpacing * zoomScale) {
                    ForEach(Array(chart.slices.enumerated()), id: \.offset) { index, slice in
                        let pct = total > 0 ? (slice.value / total) * 100 : 0
                        HStack(spacing: Metrics.legendItemSpacing * zoomScale) {
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(Self.slicePalette[index % Self.slicePalette.count])
                                .frame(width: Metrics.swatchSize * zoomScale, height: Metrics.swatchSize * zoomScale)
                            Text(slice.label)
                                .font(.ui(size: Metrics.labelFontSize * zoomScale, weight: .medium))
                                .foregroundStyle(Color.difText)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Text(chart.showData
                                 ? String(format: "%.0f%% (%.4g)", pct, slice.value)
                                 : String(format: "%.0f%%", pct))
                                .font(.code(Metrics.valueFontSize * zoomScale))
                                .foregroundStyle(Color.difText2)
                        }
                    }
                }
                .frame(minWidth: Metrics.legendMinWidth * zoomScale, maxWidth: legendWidth)
            }
        }
        .padding(Metrics.outerPadding * zoomScale)
    }
}

// MARK: - Fullscreen / Zoom Preview Sheet

struct MermaidFullscreenPreviewSheet: View {
    let diagram: MermaidDiagram
    let sourceCode: String
    let onCopy: () -> Void
    let onOpenInBrowser: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1.15
    @State private var showSource = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.ui(size: 13, weight: .semibold))
                    .foregroundStyle(Color.difAccent)
                Text("mermaid · \(diagram.kindBadge)")
                    .font(.code(12, weight: .semibold))
                    .foregroundStyle(Color.difText)

                Spacer()

                if !showSource {
                    HStack(spacing: 4) {
                        Button {
                            zoom = max(0.5, (zoom - 0.15))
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
                            .frame(minWidth: 40)

                        Button {
                            zoom = min(2.5, (zoom + 0.15))
                        } label: {
                            Image(systemName: "plus.magnifyingglass")
                                .font(.ui(size: 11, weight: .semibold))
                                .padding(5)
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Zoom in diagram", "放大图表"))

                        Button {
                            zoom = 1.0
                        } label: {
                            Text("100%")
                                .font(.code(10.5, weight: .medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .almaGlassChip()
                        }
                        .buttonStyle(.plain)
                        .difHelp(L("Reset diagram zoom to 100%", "重置缩放为 100%"))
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
                    }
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
                    }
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
            .background(.ultraThinMaterial)

            Rectangle().fill(Color.difHairline).frame(height: 1)

            if showSource {
                ScrollView([.horizontal, .vertical]) {
                    Text(sourceCode)
                        .font(.code(12))
                        .foregroundStyle(Color.difText)
                        .textSelection(.enabled)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color.difWindow)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    MermaidDiagramView(diagram: diagram, zoomScale: zoom)
                        .padding(20)
                }
                .background(Color.difWindow)
            }
        }
        .frame(minWidth: 680, minHeight: 460)
    }
}
