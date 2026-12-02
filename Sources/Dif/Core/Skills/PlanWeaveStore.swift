import Foundation

/// Errors thrown by `PlanWeaveStore` when mutating `.diffcode/plan/` DAGs.
enum PlanWeaveError: Error, LocalizedError, Equatable, Sendable {
    case planNotFound(String)
    case nodeNotFound(String)
    case invalidNodeState(String, PlanWeaveNodeStatus)

    var errorDescription: String? {
        switch self {
        case .planNotFound(let root):
            return "No PlanWeave graph found at \(root)/.diffcode/plan/plan.json"
        case .nodeNotFound(let id):
            return "PlanWeave node '\(id)' not found"
        case .invalidNodeState(let id, let status):
            return "PlanWeave node '\(id)' is in invalid state '\(status.rawValue)' for this operation"
        }
    }
}

/// Persisted execution state snapshot stored in `.diffcode/plan/state.json`.
struct PlanWeaveExecutionState: Codable, Equatable, Sendable {
    var graphID: UUID
    var nodeStatuses: [String: PlanWeaveNodeStatus]
    var reviewCycles: [String: Int]
    var updatedAt: Date

    init(graph: PlanWeaveGraph, updatedAt: Date = Date()) {
        self.graphID = graph.id
        self.nodeStatuses = Dictionary(
            graph.nodes.map { ($0.id, $0.status) },
            uniquingKeysWith: { _, latest in latest }
        )
        self.reviewCycles = Dictionary(
            graph.nodes.map { ($0.id, $0.reviewCycle) },
            uniquingKeysWith: { _, latest in latest }
        )
        self.updatedAt = updatedAt
    }
}

/// File-backed DAG manager for `.diffcode/plan/plan.json`, `state.json`, and `results/<nodeId>.md`.
actor PlanWeaveStore {
    static let shared = PlanWeaveStore()

    static let defaultMaxReviewCycles = 3

    private let jsonEncoder = SharedJSONCodecs.makeEncoder(
        iso8601Dates: true,
        outputFormatting: [.prettyPrinted, .sortedKeys]
    )
    private let jsonDecoder = SharedJSONCodecs.makeDecoder(iso8601Dates: true)

    init() {}

    // MARK: - Paths

    private func planDirectory(repoRootPath: String) -> URL {
        URL(fileURLWithPath: repoRootPath, isDirectory: true)
            .appendingPathComponent(".diffcode", isDirectory: true)
            .appendingPathComponent("plan", isDirectory: true)
    }

    private func planFileURL(repoRootPath: String) -> URL {
        planDirectory(repoRootPath: repoRootPath).appendingPathComponent("plan.json", isDirectory: false)
    }

    private func stateFileURL(repoRootPath: String) -> URL {
        planDirectory(repoRootPath: repoRootPath).appendingPathComponent("state.json", isDirectory: false)
    }

    private func resultsDirectoryURL(repoRootPath: String) -> URL {
        planDirectory(repoRootPath: repoRootPath).appendingPathComponent("results", isDirectory: true)
    }

    private func resultFileURL(repoRootPath: String, nodeID: String) -> URL {
        let safeID = nodeID.replacingOccurrences(of: "/", with: "_")
        return resultsDirectoryURL(repoRootPath: repoRootPath).appendingPathComponent("\(safeID).md", isDirectory: false)
    }

    // MARK: - Graph Lifecycle

    /// Saves a new or updated `PlanWeaveGraph` to `.diffcode/plan/plan.json` and `state.json`.
    @discardableResult
    func savePlan(_ graph: PlanWeaveGraph) throws -> PlanWeaveGraph {
        var updated = graph
        updated.updatedAt = Date()
        try persist(updated)
        return updated
    }

    /// Loads the current `PlanWeaveGraph` for `repoRootPath`, or `nil` if none exists.
    func loadPlan(repoRootPath: String) -> PlanWeaveGraph? {
        let url = planFileURL(repoRootPath: repoRootPath)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? jsonDecoder.decode(PlanWeaveGraph.self, from: data)
    }

    /// Loads the persisted `PlanWeaveExecutionState` from `state.json`, if present.
    func loadState(repoRootPath: String) -> PlanWeaveExecutionState? {
        let url = stateFileURL(repoRootPath: repoRootPath)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return try? jsonDecoder.decode(PlanWeaveExecutionState.self, from: data)
    }

    /// Claims the next `.pending` or `.needsChanges` node whose `dependsOn` dependencies are all `.passed`.
    func claimNextReadyNode(
        repoRootPath: String,
        threadID: UUID? = nil,
        worktreePath: String? = nil
    ) throws -> PlanWeaveNode? {
        guard var graph = loadPlan(repoRootPath: repoRootPath) else {
            throw PlanWeaveError.planNotFound(repoRootPath)
        }

        let passedIDs = Set(graph.nodes.filter { $0.status == .passed }.map(\.id))
        guard let idx = graph.nodes.firstIndex(where: { node in
            (node.status == .pending || node.status == .needsChanges)
                && node.dependsOn.allSatisfy { passedIDs.contains($0) }
        }) else {
            return nil
        }

        graph.nodes[idx].status = .inProgress
        if let threadID {
            graph.nodes[idx].assignedThreadID = threadID
        }
        if let worktreePath {
            graph.nodes[idx].worktreePath = worktreePath
        }
        graph.updatedAt = Date()
        try persist(graph)
        return graph.nodes[idx]
    }

    /// Writes `results/<nodeId>.md` and transitions the node to `.inReview`.
    @discardableResult
    func submitResult(
        repoRootPath: String,
        nodeID: String,
        summary: String,
        markdownBody: String
    ) throws -> PlanWeaveNode {
        guard var graph = loadPlan(repoRootPath: repoRootPath) else {
            throw PlanWeaveError.planNotFound(repoRootPath)
        }
        guard let idx = graph.nodes.firstIndex(where: { $0.id == nodeID }) else {
            throw PlanWeaveError.nodeNotFound(nodeID)
        }

        let resultsDir = resultsDirectoryURL(repoRootPath: repoRootPath)
        try FileManager.default.createDirectory(at: resultsDir, withIntermediateDirectories: true)
        let resultURL = resultFileURL(repoRootPath: repoRootPath, nodeID: nodeID)
        try markdownBody.write(to: resultURL, atomically: true, encoding: .utf8)

        graph.nodes[idx].resultSummary = summary
        graph.nodes[idx].status = .inReview
        graph.updatedAt = Date()
        try persist(graph)
        return graph.nodes[idx]
    }

    /// Records a review verdict for `nodeID`, enforcing `maxReviewCycles` (default 3).
    ///
    /// - If `passed == true`, transitions to `.passed`.
    /// - If `passed == false`, increments `reviewCycle`: transitions to `.needsChanges` while
    ///   `reviewCycle < maxReviewCycles`, or `.failed` once `reviewCycle >= maxReviewCycles`.
    @discardableResult
    func submitReview(
        repoRootPath: String,
        nodeID: String,
        passed: Bool,
        feedback: String? = nil
    ) throws -> PlanWeaveNode {
        guard var graph = loadPlan(repoRootPath: repoRootPath) else {
            throw PlanWeaveError.planNotFound(repoRootPath)
        }
        guard let idx = graph.nodes.firstIndex(where: { $0.id == nodeID }) else {
            throw PlanWeaveError.nodeNotFound(nodeID)
        }

        if passed {
            graph.nodes[idx].status = .passed
        } else {
            graph.nodes[idx].reviewCycle += 1
            let limit = max(1, graph.nodes[idx].maxReviewCycles)
            if graph.nodes[idx].reviewCycle >= limit {
                graph.nodes[idx].status = .failed
            } else {
                graph.nodes[idx].status = .needsChanges
            }
            if let feedback, !feedback.isEmpty {
                let existing = graph.nodes[idx].resultSummary ?? ""
                graph.nodes[idx].resultSummary = existing.isEmpty
                    ? "Review feedback: \(feedback)"
                    : "\(existing)\nReview feedback: \(feedback)"
            }
        }

        graph.updatedAt = Date()
        try persist(graph)
        return graph.nodes[idx]
    }

    /// Reads `results/<nodeId>.md` if it exists.
    func loadResultMarkdown(repoRootPath: String, nodeID: String) -> String? {
        try? String(contentsOf: resultFileURL(repoRootPath: repoRootPath, nodeID: nodeID), encoding: .utf8)
    }

    // MARK: - Persistence

    private func persist(_ graph: PlanWeaveGraph) throws {
        let dir = planDirectory(repoRootPath: graph.repoRootPath)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let planData = try jsonEncoder.encode(graph)
        try planData.write(to: planFileURL(repoRootPath: graph.repoRootPath), options: .atomic)

        let state = PlanWeaveExecutionState(graph: graph, updatedAt: graph.updatedAt)
        let stateData = try jsonEncoder.encode(state)
        try stateData.write(to: stateFileURL(repoRootPath: graph.repoRootPath), options: .atomic)
    }
}
