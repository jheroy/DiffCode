import Foundation

/// Fuzzy file-name matching in the spirit of IntelliJ's "Go to File": characters must appear
/// in order, and matches at word starts, camelCase humps and inside the file name score higher.
enum Fuzzy {
    struct Match {
        var score: Int
        /// Matched character offsets into the candidate's UTF-8 bytes (ASCII-safe for highlighting).
        var positions: [Int]
    }

    @inline(__always) private static func lower(_ c: UInt8) -> UInt8 { (c >= 65 && c <= 90) ? c + 32 : c }
    @inline(__always) private static func isUpper(_ c: UInt8) -> Bool { c >= 65 && c <= 90 }
    @inline(__always) private static func isSeparator(_ c: UInt8) -> Bool {
        c == 47 || c == 95 || c == 45 || c == 46 || c == 32
    }

    /// Reusable per-worker scratch buffers so `rank` does zero heap allocations per candidate.
    private final class Scratch {
        var previous: [Int] = []
        var current: [Int] = []

        func ensureCapacity(_ width: Int) {
            if previous.count < width {
                previous = [Int](repeating: 0, count: max(width, 256))
                current = [Int](repeating: 0, count: max(width, 256))
            }
        }
    }

    /// Scores `candidate` against a lowercased query. Returns nil when the query is not a subsequence.
    static func match(query: [UInt8], candidate: String, wantPositions: Bool) -> Match? {
        let scratch = Scratch()
        return match(query: query, candidate: candidate, wantPositions: wantPositions, scratch: scratch)
    }

    private static func match(query: [UInt8], candidate: String, wantPositions: Bool, scratch: Scratch) -> Match? {
        var candidate = candidate
        return candidate.withUTF8 { buf -> Match? in
            let n = buf.count, m = query.count
            guard m > 0, n >= m, let base = buf.baseAddress else { return nil }

            // Single forward pass: reject non-subsequences and record last '/' + first match index.
            var qi = 0
            var nameStart = 0
            var firstWholeMatch = -1
            var i = 0
            while i < n {
                let c = base[i]
                if c == 47 { nameStart = i + 1 }
                if qi < m, lower(c) == query[qi] {
                    if qi == 0 { firstWholeMatch = i }
                    qi += 1
                }
                i += 1
            }
            guard qi == m else { return nil }

            // Check whether query is a subsequence of the filename alone before running DP on it.
            let nameLen = n - nameStart
            if nameLen >= m {
                var nqi = 0
                var firstNameMatch = -1
                var j = nameStart
                while j < n {
                    if lower(base[j]) == query[nqi] {
                        if nqi == 0 { firstNameMatch = j }
                        nqi += 1
                        if nqi == m { break }
                    }
                    j += 1
                }
                if nqi == m, let inName = score(base: base, count: n, from: nameStart, firstMatch: firstNameMatch,
                                                query: query, wantPositions: wantPositions, scratch: scratch) {
                    var result = inName
                    result.score += 1000 - min(400, nameLen) // shorter names win ties
                    return result
                }
            }

            guard var whole = score(base: base, count: n, from: 0, firstMatch: firstWholeMatch,
                                    query: query, wantPositions: wantPositions, scratch: scratch) else { return nil }
            whole.score -= min(300, n)
            return whole
        }
    }

    /// DP scorer using reusable scratch buffers and pointer indexing for low-overhead matching.
    private static func score(base: UnsafePointer<UInt8>, count n: Int, from: Int, firstMatch: Int,
                              query: [UInt8], wantPositions: Bool, scratch: Scratch) -> Match? {
        let m = query.count
        let width = n - from
        guard width >= m else { return nil }

        let negative = Int.min / 4
        let startJ = max(0, firstMatch - from)

        // Fast path for 1-character queries: no DP arrays needed at all.
        if m == 1 {
            let target = query[0]
            var best = negative
            var bestJ = -1
            var j = startJ
            while j < width {
                let i = from + j
                if lower(base[i]) == target {
                    let b: Int
                    if i == from { b = 40 }
                    else {
                        let prev = base[i - 1]
                        if isSeparator(prev) { b = 30 }
                        else if isUpper(base[i]) && !isUpper(prev) { b = 28 }
                        else { b = 0 }
                    }
                    let s = 10 + b - min(j, 20)
                    if s > best { best = s; bestJ = j }
                }
                j += 1
            }
            guard bestJ >= 0 else { return nil }
            return Match(score: best, positions: wantPositions ? [from + bestJ] : [])
        }

        scratch.ensureCapacity(width)
        var backtrack: [[Int32]] = wantPositions ? Array(repeating: [Int32](repeating: -1, count: width), count: m) : []

        let bestResult: (score: Int, bestIndex: Int) = scratch.previous.withUnsafeMutableBufferPointer { prevBuf in
            scratch.current.withUnsafeMutableBufferPointer { currBuf in
                var prevPtr = prevBuf.baseAddress!
                var currPtr = currBuf.baseAddress!

                // Row 0
                let q0 = query[0]
                var j = 0
                while j < startJ {
                    prevPtr[j] = negative
                    j += 1
                }
                while j < width {
                    let i = from + j
                    let c = base[i]
                    if lower(c) == q0 {
                        let b: Int
                        if i == from { b = 40 }
                        else {
                            let prev = base[i - 1]
                            if isSeparator(prev) { b = 30 }
                            else if isUpper(c) && !isUpper(prev) { b = 28 }
                            else { b = 0 }
                        }
                        prevPtr[j] = 10 + b - min(j, 20)
                    } else {
                        prevPtr[j] = negative
                    }
                    j += 1
                }

                // Rows 1..<m
                var qi = 1
                while qi < m {
                    let target = query[qi]
                    var bestPrev = negative
                    var bestPrevIndex = -1
                    var col = 0
                    while col < width {
                        currPtr[col] = negative
                        if col >= qi {
                            let i = from + col
                            let c = base[i]
                            if lower(c) == target {
                                var best = negative
                                var bestFrom = -1
                                let diag = prevPtr[col - 1]
                                if diag > negative {
                                    best = diag + 45
                                    bestFrom = col - 1
                                }
                                if bestPrev > negative {
                                    let b: Int
                                    if i == from { b = 40 }
                                    else {
                                        let prev = base[i - 1]
                                        if isSeparator(prev) { b = 30 }
                                        else if isUpper(c) && !isUpper(prev) { b = 28 }
                                        else { b = 0 }
                                    }
                                    let jump = bestPrev + 8 + b
                                    if jump > best { best = jump; bestFrom = bestPrevIndex }
                                }
                                if bestFrom >= 0 {
                                    currPtr[col] = best
                                    if wantPositions { backtrack[qi][col] = Int32(bestFrom) }
                                }
                            }
                        }
                        if col > 0 {
                            let prevVal = prevPtr[col - 1]
                            if prevVal > bestPrev { bestPrev = prevVal; bestPrevIndex = col - 1 }
                        }
                        col += 1
                    }
                    swap(&prevPtr, &currPtr)
                    qi += 1
                }

                var best = negative
                var bestIndex = -1
                var col = m - 1
                while col < width {
                    let v = prevPtr[col]
                    if v > best { best = v; bestIndex = col }
                    col += 1
                }
                return (best, bestIndex)
            }
        }

        guard bestResult.bestIndex >= 0 else { return nil }

        var positions: [Int] = []
        if wantPositions {
            positions.reserveCapacity(m)
            var j = bestResult.bestIndex
            var qi = m - 1
            while qi >= 0, j >= 0 {
                positions.append(from + j)
                j = Int(backtrack[qi][j])
                qi -= 1
            }
            positions.reverse()
        }
        return Match(score: bestResult.score, positions: positions)
    }

    struct Ranked {
        var path: String
        var score: Int
        var positions: [Int]
    }

    /// Top `limit` matches for `query` among `paths`, best first.
    static func rank(query: String, in paths: [String], limit: Int, isCancelled: @escaping @Sendable () -> Bool = { false }) -> [Ranked] {
        let q = Array(query.lowercased().utf8).filter { $0 != 32 }
        guard !q.isEmpty, !paths.isEmpty else { return [] }

        var scored: [(Int, Int)] = [] // (score, index)
        let count = paths.count

        if count >= 2048 {
            let chunkCount = min(max(ProcessInfo.processInfo.activeProcessorCount, 2), 8)
            let chunkSize = (count + chunkCount - 1) / chunkCount
            final class Bucket: @unchecked Sendable {
                var items: [(Int, Int)] = []
            }
            let buckets = (0..<chunkCount).map { _ in Bucket() }
            DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
                let start = chunk * chunkSize
                let end = min(start + chunkSize, count)
                guard start < end else { return }
                let scratch = Scratch()
                var local: [(Int, Int)] = []
                local.reserveCapacity(256)
                for index in start..<end {
                    if (index - start) & 0x1FF == 0, isCancelled() { return }
                    if let m = match(query: q, candidate: paths[index], wantPositions: false, scratch: scratch) {
                        local.append((m.score, index))
                    }
                }
                buckets[chunk].items = local
            }
            if isCancelled() { return [] }
            let total = buckets.reduce(0) { $0 + $1.items.count }
            scored.reserveCapacity(total)
            for bucket in buckets {
                scored.append(contentsOf: bucket.items)
            }
        } else {
            let scratch = Scratch()
            scored.reserveCapacity(256)
            for (index, path) in paths.enumerated() {
                if index & 0x3FF == 0, isCancelled() { return [] }
                if let m = match(query: q, candidate: path, wantPositions: false, scratch: scratch) {
                    scored.append((m.score, index))
                }
            }
        }

        if isCancelled() { return [] }
        scored.sort { $0.0 != $1.0 ? $0.0 > $1.0 : paths[$0.1].utf8.count < paths[$1.1].utf8.count }
        let scratch = Scratch()
        return scored.prefix(limit).compactMap { entry in
            let path = paths[entry.1]
            guard let m = match(query: q, candidate: path, wantPositions: true, scratch: scratch) else { return nil }
            return Ranked(path: path, score: m.score, positions: m.positions)
        }
    }
}
