import AppKit
import SwiftUI

// MARK: - Alma 3D Particle Orb (1:1 Port of Alma's 9-Mode Canvas Orb)

/// Rendering algorithm mode matching Alma's 9 procedural 3D particle / morph presets.
enum AlmaOrbMode: String, CaseIterable, Hashable, Sendable {
    case orbits
    case globe
    case rubik
    case wave
    case web
    case braid
    case ribbon
    case ring
    case morph
}

/// High-level semantic state mapped onto an `AlmaOrbMode`.
enum AlmaOrbState: String, CaseIterable, Hashable, Sendable {
    case working
    case searching
    case solving
    case listening
    case connecting
    case weaving
    case composing
    case breathing
    case shaping

    var mode: AlmaOrbMode {
        switch self {
        case .working: return .orbits
        case .searching: return .globe
        case .solving: return .rubik
        case .listening: return .wave
        case .connecting: return .web
        case .weaving: return .braid
        case .composing: return .ribbon
        case .breathing: return .ring
        case .shaping: return .morph
        }
    }
}

/// Activity role mapped to an `AlmaOrbState`, mirroring Alma's `jls` dictionary.
enum AlmaOrbActivityKind: String, CaseIterable, Hashable, Sendable {
    case analyzing
    case thinking
    case searchingMemory
    case choosingSkills
    case choosingTools
    case compacting
    case followingThread

    var state: AlmaOrbState {
        switch self {
        case .analyzing: return .shaping
        case .thinking: return .solving
        case .searchingMemory: return .searching
        case .choosingSkills: return .shaping
        case .choosingTools: return .connecting
        case .compacting: return .weaving
        case .followingThread: return .working
        }
    }
}

/// Pure, thread-safe 3D particle generator & depth projection engine matching Alma's `cls` renderer.
enum AlmaOrbSampler: Sendable {
    struct Dot: Sendable {
        var x: Double
        var y: Double
        var z: Double
        var r: Double
        var shade: Double
        var alpha: Double
    }

    struct Segment: Sendable {
        var x1: Double
        var y1: Double
        var x2: Double
        var y2: Double
        var shade: Double
        var alpha: Double
        var width: Double
    }

    struct Preset: Sendable {
        let mode: AlmaOrbMode
        let speed: Double
        let countMul: Double
        let sizeMul: Double
        let rsPow: Double
        let rMin: Double
        let rBase: Double
        let rDepth: Double
        let rBoost: Double
        let rActive: Double
        let inkFar: Double
        let inkSpan: Double
        let orbitN: Int
        let ghostN: Int
        let ghostR: Double
        let ghostA: Double
        let particles: Int
        let partR: Double
        let partRDepth: Double
        let latRings: Int
        let lonDensity: Int
        let rings: Int
        let moveCount: Int
        let nodeN: Int
        let threshold: Double
        let signals: Int
        let nodeR: Double
        let nodeRDepth: Double
        let lineW: Double
        let strandN: Int
        let turns: Int
        let lanes: Int
        let segs: Int
        let spin: Double
        let faceOn: Bool
        let bandMul: Double
        let wobMul: Double
        let scanMul: Double
        let dimBase: Double
        let spread: Double
        let rDot: Double
        let iconD: Double

        static func resolve(state: AlmaOrbState, size: CGFloat) -> Preset {
            let mode = state.mode
            let compact = size <= 36
            let countMul: Double
            let sizeMul: Double
            let speed: Double
            var spin = 1.0
            var bandMul = 1.0
            var wobMul = 1.0
            var scanMul = 1.0
            var dimBase = 1.0
            var spread = 1.0

            switch mode {
            case .orbits:
                speed = compact ? 3.9 : 1.885
                countMul = compact ? 0.238 : 1.0
                sizeMul = compact ? 2.4 : 1.0
            case .globe:
                speed = compact ? 2.665 : 2.015
                countMul = compact ? 0.105 : 0.42
                sizeMul = compact ? 1.75 : 1.15
                scanMul = compact ? 4.335 : 4.08
                dimBase = 0.45
            case .rubik:
                speed = compact ? 1.95 : 1.82
                countMul = compact ? 0.088 : 0.35
                sizeMul = compact ? 1.9 : 1.05
            case .wave:
                speed = compact ? 3.998 : 4.388
                countMul = compact ? 0.105 : 0.341
                sizeMul = compact ? 1.6 : 1.0
            case .web:
                speed = compact ? 6.63 : 3.315
                countMul = compact ? 0.25 : 1.35
                sizeMul = compact ? 1.52 : 0.95
            case .braid:
                speed = compact ? 2.75 : 1.625
                countMul = compact ? 0.1125 : 0.5
                sizeMul = compact ? 1.36 : 1.0
            case .ribbon:
                speed = compact ? 3.12 : 2.34
                countMul = compact ? 0.051 : 0.25
                sizeMul = compact ? 1.073 : 0.85
                spin = 0
                bandMul = compact ? 4.94 : 3.9
                wobMul = 1.0
            case .ring:
                speed = compact ? 3.78 : 3.24
                countMul = compact ? 0.028 : 0.25
                sizeMul = compact ? 1.622 : 0.956
                spin = 0
                bandMul = compact ? 3.968 : 3.627
                wobMul = compact ? 0.565 : 0.368
            case .morph:
                speed = compact ? 2.08 : 2.405
                countMul = compact ? 0.53 : 0.702
                sizeMul = compact ? 1.011 : 0.395
                spread = 1.45
            }

            let rootCount = sqrt(countMul)
            func scaledPair(_ a: Int, _ b: Int) -> (Int, Int) {
                (max(2, Int((Double(a) * rootCount).rounded())), max(2, Int((Double(b) * rootCount).rounded())))
            }
            func scaledInt(_ v: Int) -> Int {
                v == 0 ? 0 : max(1, Int((Double(v) * countMul).rounded()))
            }

            let (globeLat, globeLon) = scaledPair(17, 44)
            let (rubikLat, rubikLon) = scaledPair(15, 40)
            let (waveRings, waveLon) = scaledPair(15, 40)
            let (ribbonLanes, ribbonSegs) = scaledPair(5, 88)

            return Preset(
                mode: mode,
                speed: speed,
                countMul: countMul,
                sizeMul: sizeMul,
                rsPow: 0.6,
                rMin: mode == .morph ? 0.25 : 0.3,
                rBase: (mode == .braid ? 1.2 : (mode == .ribbon || mode == .ring ? 1.1 : 0.6)) * sizeMul,
                rDepth: (mode == .braid ? 1.8 : 1.7) * sizeMul,
                rBoost: 1.0 * sizeMul,
                rActive: 0.3 * sizeMul,
                inkFar: 0.62,
                inkSpan: 0.54,
                orbitN: scaledInt(12),
                ghostN: mode == .ring ? 0 : (mode == .orbits ? scaledInt(40) : scaledInt(150)),
                ghostR: 0.9 * sizeMul,
                ghostA: 0.5,
                particles: 3,
                partR: 1.2 * sizeMul,
                partRDepth: 1.6 * sizeMul,
                latRings: mode == .globe ? globeLat : rubikLat,
                lonDensity: mode == .globe ? globeLon : (mode == .wave ? waveLon : rubikLon),
                rings: waveRings,
                moveCount: 14,
                nodeN: scaledInt(30),
                threshold: 0.72,
                signals: scaledInt(5),
                nodeR: 1.4 * sizeMul,
                nodeRDepth: 1.8 * sizeMul,
                lineW: 0.8,
                strandN: scaledInt(52),
                turns: 3,
                lanes: ribbonLanes,
                segs: ribbonSegs,
                spin: spin,
                faceOn: mode == .ring,
                bandMul: bandMul,
                wobMul: wobMul,
                scanMul: scanMul,
                dimBase: dimBase,
                spread: spread,
                rDot: 0.021 * sizeMul,
                iconD: max(0.02, 1.0 * countMul)
            )
        }
    }

    // MARK: - Math Primitives

    private static func hash2D(_ a: Double, _ b: Double) -> Double {
        let v = sin(a * 12.9898 + b * 78.233) * 43758.5453
        return v - floor(v)
    }

    private static func valueNoise(_ x: Double, _ y: Double) -> Double {
        let ix = floor(x)
        let iy = floor(y)
        var fx = x - ix
        var fy = y - iy
        fx = fx * fx * (3.0 - 2.0 * fx)
        fy = fy * fy * (3.0 - 2.0 * fy)
        let n00 = hash2D(ix, iy)
        let n10 = hash2D(ix + 1, iy)
        let n01 = hash2D(ix, iy + 1)
        let n11 = hash2D(ix + 1, iy + 1)
        return n00 + (n10 - n00) * fx + (n01 - n00) * fy + (n00 - n10 - n01 + n11) * fx * fy
    }

    private static func fibonacciPoint(index: Int, total: Int) -> (Double, Double, Double) {
        let golden = Double.pi * (3.0 - sqrt(5.0))
        let y = 1.0 - 2.0 * (Double(index) + 0.5) / Double(max(1, total))
        let r = sqrt(max(0.0, 1.0 - y * y))
        let theta = Double(index) * golden
        return (r * cos(theta), y, r * sin(theta))
    }

    private static func radiusScale(size: Double, powExp: Double) -> Double {
        pow(max(1.0, size) / 300.0, powExp)
    }

    private static func project3D(
        yaw: Double,
        pitch: Double,
        cx: Double,
        cy: Double,
        scale: Double
    ) -> (Double, Double, Double) -> (Double, Double, Double) {
        let sinP = sin(pitch)
        let cosP = cos(pitch)
        let sinY = sin(yaw)
        let cosY = cos(yaw)
        return { x, y, z in
            let rx = x * cosY + z * sinY
            let rz = -x * sinY + z * cosY
            let ry = y * cosP - rz * sinP
            let finalZ = y * sinP + rz * cosP
            return (cx + rx * scale, cy - ry * scale, finalZ)
        }
    }

    private static func angleDiff(_ a: Double, _ b: Double) -> Double {
        atan2(sin(a - b), cos(a - b))
    }

    static func positiveMod(_ x: Double, _ period: Double) -> Double {
        guard period > 0, x.isFinite else { return 0 }
        let r = x.truncatingRemainder(dividingBy: period)
        let wrapped = r < 0 ? r + period : r
        return wrapped >= period ? 0 : wrapped
    }

    // MARK: - Sample Generation

    static func sample(
        state: AlmaOrbState,
        size: Double,
        rawTime: Double,
        dots: inout [Dot],
        segments: inout [Segment]
    ) {
        dots.removeAll(keepingCapacity: true)
        segments.removeAll(keepingCapacity: true)

        let preset = Preset.resolve(state: state, size: CGFloat(size))
        let t = rawTime * preset.speed

        switch preset.mode {
        case .orbits:
            sampleOrbits(size: size, t: t, p: preset, dots: &dots)
        case .globe:
            sampleGlobe(size: size, t: t, p: preset, dots: &dots)
        case .rubik:
            sampleRubik(size: size, t: t, p: preset, dots: &dots)
        case .wave:
            sampleWave(size: size, t: t, p: preset, dots: &dots)
        case .web:
            sampleWeb(size: size, t: t, p: preset, dots: &dots, segments: &segments)
        case .braid:
            sampleBraid(size: size, t: t, p: preset, dots: &dots)
        case .ribbon, .ring:
            sampleRibbon(size: size, t: t, p: preset, dots: &dots)
        case .morph:
            sampleMorph(size: size, t: t, p: preset, dots: &dots)
        }

        dots.sort { $0.z < $1.z }
    }

    private static func sampleOrbits(size: Double, t: Double, p: Preset, dots: inout [Dot]) {
        let cx = size * 0.5
        let cy = size * 0.5
        let radius = size * 0.41
        let proj = project3D(yaw: t * 0.12, pitch: 0.3, cx: cx, cy: cy, scale: 1.0)
        let rScale = radiusScale(size: size, powExp: p.rsPow)

        for idx in 0..<p.orbitN {
            let i = Double(idx)
            let j = hash2D(i, 1.7)
            let tt = hash2D(i, 5.2)
            let e = hash2D(i, 8.9)
            let orbitRadius = radius * (0.45 + 0.52 * j)
            let phi = j * 2.0 * Double.pi
            let theta = acos(2.0 * tt - 1.0)
            let nx = sin(theta) * cos(phi)
            let ny = cos(theta)
            let nz = sin(theta) * sin(phi)

            var ux = -ny
            var uy = nx
            let uz = 0.0
            let uLen = max(1e-6, sqrt(ux * ux + uy * uy))
            ux /= uLen
            uy /= uLen

            let vx = ny * uz - nz * uy
            let vy = nz * ux - nx * uz
            let vz = nx * uy - ny * ux
            let vel = (0.25 + 0.55 * e) * (e > 0.5 ? 1.0 : -1.0)

            for g in 0..<p.ghostN {
                let ang = Double(g) / Double(max(1, p.ghostN)) * 2.0 * Double.pi
                let px = (ux * cos(ang) + vx * sin(ang)) * orbitRadius
                let py = (uy * cos(ang) + vy * sin(ang)) * orbitRadius
                let pz = (uz * cos(ang) + vz * sin(ang)) * orbitRadius
                let (sx, sy, sz) = proj(px, py, pz)
                let depth = (sz / max(1e-4, orbitRadius) + 1.0) * 0.5
                dots.append(Dot(
                    x: sx,
                    y: sy,
                    z: sz,
                    r: max(p.rMin, p.ghostR * rScale),
                    shade: 0.72,
                    alpha: p.ghostA * (0.4 + 0.6 * depth)
                ))
            }

            for k in 0..<p.particles {
                let ang = t * vel + Double(k) / Double(max(1, p.particles)) * 2.0 * Double.pi + tt * 6.0
                let px = (ux * cos(ang) + vx * sin(ang)) * orbitRadius
                let py = (uy * cos(ang) + vy * sin(ang)) * orbitRadius
                let pz = (uz * cos(ang) + vz * sin(ang)) * orbitRadius
                let (sx, sy, sz) = proj(px, py, pz)
                let depth = (sz / max(1e-4, orbitRadius) + 1.0) * 0.5
                dots.append(Dot(
                    x: sx,
                    y: sy,
                    z: sz,
                    r: max(p.rMin, (p.partR + p.partRDepth * depth) * rScale),
                    shade: 0.3 - 0.22 * depth,
                    alpha: 1.0
                ))
            }
        }
    }

    private static func sampleGlobe(size: Double, t: Double, p: Preset, dots: inout [Dot]) {
        let cx = size * 0.5
        let cy = size * 0.5
        let radius = size * 0.41
        let pitch = 0.4 + 0.06 * sin(t * 0.35)
        let proj = project3D(yaw: t * 0.5, pitch: pitch, cx: cx, cy: cy, scale: radius)
        let scanAngle = t * (0.5 + (1.7 - 0.5) * p.scanMul)
        let rScale = radiusScale(size: size, powExp: p.rsPow)

        for ring in 0...p.latRings {
            let lat = -Double.pi * 0.5 + Double(ring) / Double(max(1, p.latRings)) * Double.pi
            let cosLat = cos(lat)
            let sinLat = sin(lat)
            let lonCount = max(1, Int((abs(cosLat) * Double(p.lonDensity)).rounded()))
            for l in 0..<lonCount {
                let lon = Double(l) / Double(lonCount) * 2.0 * Double.pi
                let (sx, sy, sz) = proj(cosLat * cos(lon), sinLat, cosLat * sin(lon))
                let depth = (sz + 1.0) * 0.5
                let delta = angleDiff(lon + t * 0.5, scanAngle)
                let pulse = exp(-(delta * delta) / 0.18) * max(0.0, sz)
                dots.append(Dot(
                    x: sx,
                    y: sy,
                    z: sz,
                    r: max(p.rMin, (p.rBase + p.rDepth * depth + p.rBoost * pulse) * rScale),
                    shade: p.inkFar - p.inkSpan * depth,
                    alpha: p.dimBase + (1.0 - p.dimBase) * min(1.0, pulse)
                ))
            }
        }
    }

    private static func sampleRubik(size: Double, t: Double, p: Preset, dots: inout [Dot]) {
        let cx = size * 0.5
        let cy = size * 0.5
        let radius = size * 0.41
        let proj = project3D(yaw: t * 0.55, pitch: 0.35 + 0.1 * sin(t * 0.9), cx: cx, cy: cy, scale: radius)
        let rScale = radiusScale(size: size, powExp: p.rsPow)

        let moveCount = max(1, p.moveCount)
        let stepDur = 0.42
        let holdDur = 1.2
        let period = Double(2 * moveCount) * stepDur + holdDur
        let phase = positiveMod(t, period)
        var amounts = [Double](repeating: 0, count: moveCount)
        var activeMove = -1
        if phase < Double(2 * moveCount) * stepDur {
            let h = min(2 * moveCount - 1, max(0, Int(floor(phase / stepDur))))
            let frac = (phase - Double(h) * stepDur) / stepDur
            let eased = 1.0 - pow(1.0 - min(1.0, frac / 0.7), 3.0)
            if h < moveCount {
                for i in 0..<h { amounts[i] = 1.0 }
                amounts[h] = eased
                activeMove = h
            } else {
                let b = 2 * moveCount - 1 - h
                for i in 0..<b { amounts[i] = 1.0 }
                amounts[b] = 1.0 - eased
                activeMove = b
            }
        }

        // Precompute move slices deterministically.
        var axes = [Int](repeating: 0, count: moveCount)
        var los = [Double](repeating: 0, count: moveCount)
        var his = [Double](repeating: 0, count: moveCount)
        var angs = [Double](repeating: 0, count: moveCount)
        for n in 0..<moveCount {
            let nd = Double(n)
            axes[n] = min(2, Int(floor(hash2D(nd, 2.3) * 3.0)))
            let lo = -1.0 + 0.5 * Double(min(3, Int(floor(hash2D(nd, 5.9) * 4.0))))
            los[n] = lo
            his[n] = lo + 0.5
            angs[n] = (hash2D(nd, 7.7) < 0.5 ? 1.0 : -1.0) * Double.pi * 0.5
        }

        for ring in 0...p.latRings {
            let lat = -Double.pi * 0.5 + Double(ring) / Double(max(1, p.latRings)) * Double.pi
            let cosLat = cos(lat)
            let sinLat = sin(lat)
            let lonCount = max(1, Int((abs(cosLat) * Double(p.lonDensity)).rounded()))
            for l in 0..<lonCount {
                let lon = Double(l) / Double(lonCount) * 2.0 * Double.pi
                var px = cosLat * cos(lon)
                var py = sinLat
                var pz = cosLat * sin(lon)
                var isActiveSlice = false
                for d in 0..<moveCount where amounts[d] > 0 {
                    let coord = axes[d] == 0 ? px : (axes[d] == 1 ? py : pz)
                    if coord < los[d] || coord >= his[d] { continue }
                    if d == activeMove { isActiveSlice = true }
                    let g = angs[d] * amounts[d]
                    let cg = cos(g)
                    let sg = sin(g)
                    if axes[d] == 0 {
                        let ny = py * cg - pz * sg
                        pz = py * sg + pz * cg
                        py = ny
                    } else if axes[d] == 1 {
                        let nx = px * cg + pz * sg
                        pz = -px * sg + pz * cg
                        px = nx
                    } else {
                        let nx = px * cg - py * sg
                        py = px * sg + py * cg
                        px = nx
                    }
                }
                let (sx, sy, sz) = proj(px, py, pz)
                let depth = (sz + 1.0) * 0.5
                dots.append(Dot(
                    x: sx,
                    y: sy,
                    z: sz,
                    r: max(p.rMin, (p.rBase + p.rDepth * depth + (isActiveSlice ? p.rActive : 0.0)) * rScale),
                    shade: p.inkFar - p.inkSpan * depth - (isActiveSlice ? 0.14 : 0.0),
                    alpha: 1.0
                ))
            }
        }
    }

    private static func sampleWave(size: Double, t: Double, p: Preset, dots: inout [Dot]) {
        let cx = size * 0.5
        let cy = size * 0.5
        let radius = size * 0.437
        let proj = project3D(yaw: t * 0.18, pitch: 0.38, cx: cx, cy: cy, scale: 1.0)
        let rScale = radiusScale(size: size, powExp: p.rsPow)

        for v in 0...p.rings {
            let lat = -Double.pi * 0.5 + Double(v) / Double(max(1, p.rings)) * Double.pi
            let cosLat = cos(lat)
            let sinLat = sin(lat)
            let wave = 0.62 * sin(t * 2.1 - Double(v) * 0.52) + 0.38 * sin(t * 1.27 + Double(v) * 0.83)
            let ringR = radius * (0.88 + 0.105 * wave)
            let lonCount = max(1, Int((abs(cosLat) * Double(p.lonDensity)).rounded()))
            let boost = max(0.0, wave)
            for l in 0..<lonCount {
                let lon = Double(l) / Double(lonCount) * 2.0 * Double.pi
                let (sx, sy, sz) = proj(cosLat * cos(lon) * ringR, sinLat * ringR, cosLat * sin(lon) * ringR)
                let depth = (sz / max(1e-4, radius) + 1.0) * 0.5
                dots.append(Dot(
                    x: sx,
                    y: sy,
                    z: sz,
                    r: max(p.rMin, (p.rBase + p.rDepth * depth) * (1.0 + 0.4 * boost) * rScale),
                    shade: 0.66 - 0.56 * depth - 0.1 * boost,
                    alpha: 1.0
                ))
            }
        }
    }

    private static func sampleWeb(
        size: Double,
        t: Double,
        p: Preset,
        dots: inout [Dot],
        segments: inout [Segment]
    ) {
        let cx = size * 0.5
        let cy = size * 0.5
        let radius = size * 0.4 * p.spread
        let proj = project3D(yaw: t * 0.12, pitch: 0.32, cx: cx, cy: cy, scale: radius)
        let rScale = radiusScale(size: size, powExp: p.rsPow)

        var nodes: [(Double, Double, Double)] = []
        nodes.reserveCapacity(p.nodeN)
        for m in 0..<p.nodeN {
            let md = Double(m)
            let base = fibonacciPoint(index: m, total: p.nodeN)
            let dx = base.0 + 0.3 * (valueNoise(md * 0.31 + 9.0, t * 0.24) - 0.5) * 2.0
            let dy = base.1 + 0.3 * (valueNoise(md * 0.53 + 27.0, t * 0.21) - 0.5) * 2.0
            let dz = base.2 + 0.3 * (valueNoise(md * 0.77 + 55.0, t * 0.27) - 0.5) * 2.0
            let len = max(1e-6, sqrt(dx * dx + dy * dy + dz * dz))
            nodes.append((dx / len, dy / len, dz / len))
        }

        for m in 0..<p.nodeN {
            for n in (m + 1)..<p.nodeN {
                let dx = nodes[m].0 - nodes[n].0
                let dy = nodes[m].1 - nodes[n].1
                let dz = nodes[m].2 - nodes[n].2
                let dist = sqrt(dx * dx + dy * dy + dz * dz)
                guard dist < p.threshold else { continue }
                let (x1, y1, z1) = proj(nodes[m].0, nodes[m].1, nodes[m].2)
                let (x2, y2, z2) = proj(nodes[n].0, nodes[n].1, nodes[n].2)
                let depth = ((z1 + z2) * 0.5 + 1.0) * 0.5
                segments.append(Segment(
                    x1: x1,
                    y1: y1,
                    x2: x2,
                    y2: y2,
                    shade: 0.42,
                    alpha: (1.0 - dist / p.threshold) * (0.3 + 0.55 * depth),
                    width: max(0.6, p.lineW * rScale)
                ))
            }
        }

        for m in 0..<p.nodeN {
            let (sx, sy, sz) = proj(nodes[m].0, nodes[m].1, nodes[m].2)
            let depth = (sz + 1.0) * 0.5
            let pulse = 1.0 + 0.25 * sin(t * 1.4 + Double(m) * 2.7)
            dots.append(Dot(
                x: sx,
                y: sy,
                z: sz,
                r: max(p.rMin, (p.nodeR + p.nodeRDepth * depth) * pulse * rScale),
                shade: 0.55 - 0.45 * depth,
                alpha: 1.0
            ))
        }

        if p.nodeN >= 2 {
            for m in 0..<p.signals {
                let md = Double(m)
                let raw = t * 0.55 + md * 7.31
                let step = floor(raw)
                let src = Int(floor(hash2D(step, md * 3.1 + 1.7) * Double(p.nodeN))) % p.nodeN
                let dst = Int(floor(hash2D(step, md * 5.7 + 4.2) * Double(p.nodeN))) % p.nodeN
                if src == dst { continue }
                let frac = raw - step
                let ix = nodes[src].0 + (nodes[dst].0 - nodes[src].0) * frac
                let iy = nodes[src].1 + (nodes[dst].1 - nodes[src].1) * frac
                let iz = nodes[src].2 + (nodes[dst].2 - nodes[src].2) * frac
                let len = max(1e-6, sqrt(ix * ix + iy * iy + iz * iz))
                let (sx, sy, sz) = proj(ix / len, iy / len, iz / len)
                let depth = (sz + 1.0) * 0.5
                dots.append(Dot(
                    x: sx,
                    y: sy,
                    z: sz,
                    r: max(p.rMin, (p.nodeR * 1.5 + p.nodeRDepth * depth) * rScale),
                    shade: 0.05,
                    alpha: 0.5 + 0.5 * depth
                ))
            }
        }
    }

    private static func sampleBraid(size: Double, t: Double, p: Preset, dots: inout [Dot]) {
        let cx = size * 0.5
        let cy = size * 0.5
        let radius = size * 0.38
        let proj = project3D(yaw: t * 0.4, pitch: 0.3, cx: cx, cy: cy, scale: 1.0)
        let rScale = radiusScale(size: size, powExp: p.rsPow)

        for u in 0..<p.ghostN {
            let pt = fibonacciPoint(index: u, total: p.ghostN)
            let (sx, sy, sz) = proj(pt.0 * radius, pt.1 * radius, pt.2 * radius)
            let depth = (sz / max(1e-4, radius) + 1.0) * 0.5
            dots.append(Dot(
                x: sx,
                y: sy,
                z: sz,
                r: max(p.rMin, 0.8 * rScale),
                shade: 0.78,
                alpha: 0.1 + 0.22 * depth
            ))
        }

        for strand in 0..<3 {
            let offset = Double(strand) / 3.0 * 2.0 * Double.pi
            for s in 0..<p.strandN {
                let raw = Double(s) / Double(max(1, p.strandN)) + t * 0.045
                let e = ((raw - floor(raw)) * 2.0 - 1.0) * 0.96
                let ring = sqrt(max(0.0, 1.0 - e * e))
                let edgeFade = min(1.0, (1.0 - abs(e)) / 0.1)
                let ang = e * Double.pi * Double(p.turns) + offset
                let radial = 1.0 + 0.075 * sin(e * Double.pi * Double(p.turns) * 2.0 + offset * 2.0 + t * 0.8)
                let r = ring * radius * radial
                let (sx, sy, sz) = proj(cos(ang) * r, e * radius * radial, sin(ang) * r)
                let depth = (sz / max(1e-4, radius) + 1.0) * 0.5
                dots.append(Dot(
                    x: sx,
                    y: sy,
                    z: sz,
                    r: max(p.rMin, (p.rBase + p.rDepth * depth) * rScale),
                    shade: 0.55 - 0.45 * depth,
                    alpha: edgeFade * (0.45 + 0.55 * depth)
                ))
            }
        }
    }

    private static func sampleRibbon(size: Double, t: Double, p: Preset, dots: inout [Dot]) {
        let cx = size * 0.5
        let cy = size * 0.5
        let radius = size * 0.39
        let tilt = 0.3
        let proj = project3D(yaw: t * 0.1 * p.spin, pitch: tilt, cx: cx, cy: cy, scale: 1.0)
        let rScale = radiusScale(size: size, powExp: p.rsPow)

        for u in 0..<p.ghostN {
            let pt = fibonacciPoint(index: u, total: p.ghostN)
            let (sx, sy, sz) = proj(pt.0 * radius, pt.1 * radius, pt.2 * radius)
            let depth = (sz / max(1e-4, radius) + 1.0) * 0.5
            dots.append(Dot(
                x: sx,
                y: sy,
                z: sz,
                r: max(p.rMin, 0.8 * rScale),
                shade: 0.78,
                alpha: 0.1 + 0.22 * depth
            ))
        }

        let rotA = t * 0.24 * p.spin
        let rotB = p.faceOn ? -tilt : (0.55 + 0.3 * sin(t * 0.18) * p.spin)
        let tX = cos(rotA), tY = 0.0, tZ = sin(rotA)
        let aX = -tZ * sin(rotB), aY = cos(rotB), aZ = tX * sin(rotB)
        let pX = tY * aZ - tZ * aY
        let pY = tZ * aX - tX * aZ
        let pZ = tX * aY - tY * aX
        let wobAmp = 0.23 * p.wobMul
        let baseR = p.faceOn ? radius / (1.0 + 0.85 * wobAmp) : radius
        let bandCount = max(1, Int((Double(p.lanes) * p.bandMul).rounded()))

        for u in 0..<bandCount {
            let laneOffset = (Double(u) - Double(bandCount - 1) * 0.5) * 0.075
            let edgeNorm = abs(Double(u) - Double(bandCount - 1) * 0.5) / Double(max(1, bandCount - 1)) * 2.0
            for seg in 0..<p.segs {
                let ang = Double(seg) / Double(max(1, p.segs)) * 2.0 * Double.pi
                let wob = (0.16 * sin(ang * 3.0 - t * 1.7 + Double(u) * 0.22) + 0.07 * sin(ang * 5.0 + t * 1.1)) * p.wobMul
                let radialMul = p.faceOn ? (1.0 + wob) : 1.0
                let latOffset = p.faceOn ? laneOffset : (laneOffset + wob)
                let ix = tX * cos(ang) + aX * sin(ang) + pX * latOffset
                let iy = tY * cos(ang) + aY * sin(ang) + pY * latOffset
                let iz = tZ * cos(ang) + aZ * sin(ang) + pZ * latOffset
                let len = max(1e-6, sqrt(ix * ix + iy * iy + iz * iz))
                let rr = baseR * radialMul
                let (sx, sy, sz) = proj(ix / len * rr, iy / len * rr, iz / len * rr)
                let depth = (sz / max(1e-4, radius) + 1.0) * 0.5
                dots.append(Dot(
                    x: sx,
                    y: sy,
                    z: sz,
                    r: max(p.rMin, (p.rBase + p.rDepth * depth) * (1.0 - 0.25 * edgeNorm) * rScale),
                    shade: 0.52 - 0.44 * depth + 0.18 * edgeNorm,
                    alpha: 0.4 + 0.6 * depth
                ))
            }
        }
    }

    private static func sampleMorph(size: Double, t: Double, p: Preset, dots: inout [Dot]) {
        func polygonSampler(_ vertices: [(Double, Double)]) -> (Double) -> (Double, Double) {
            var segLens: [Double] = []
            var total = 0.0
            for i in 0..<vertices.count {
                let a = vertices[i]
                let b = vertices[(i + 1) % vertices.count]
                let d = hypot(b.0 - a.0, b.1 - a.1)
                segLens.append(d)
                total += d
            }
            return { u in
                var dist = u * total
                var idx = 0
                while idx < vertices.count - 1 && dist > segLens[idx] {
                    dist -= segLens[idx]
                    idx += 1
                }
                let a = vertices[idx]
                let b = vertices[(idx + 1) % vertices.count]
                let frac = segLens[idx] > 0 ? min(1.0, dist / segLens[idx]) : 0.0
                return (a.0 + (b.0 - a.0) * frac, a.1 + (b.1 - a.1) * frac)
            }
        }

        let circleFn: (Double) -> (Double, Double) = { u in
            let ang = -Double.pi * 0.5 + u * 2.0 * Double.pi
            return (cos(ang) * 0.24, sin(ang) * 0.24)
        }
        let triFn = polygonSampler([(0, -0.26), (0.24, 0.16), (-0.24, 0.16)])
        let squareFn = polygonSampler([(0, -0.2), (0.2, -0.2), (0.2, 0.2), (-0.2, 0.2), (-0.2, -0.2)])
        let shapes = [circleFn, triFn, squareFn]

        let holdDur = 1.4
        let morphDur = 0.9
        let cycle = holdDur + morphDur
        let wrapped = positiveMod(t, cycle * Double(shapes.count))
        let shapeIdx = min(shapes.count - 1, max(0, Int(floor(wrapped / cycle))))
        let localT = wrapped - Double(shapeIdx) * cycle
        let rawMorph = localT > holdDur ? (localT - holdDur) / morphDur : 0.0
        let morph = rawMorph * rawMorph * (3.0 - 2.0 * rawMorph)

        let fromShape = shapes[shapeIdx]
        let toShape = shapes[(shapeIdx + 1) % shapes.count]
        let sampleCount = 160
        var poly: [(Double, Double)] = []
        poly.reserveCapacity(sampleCount)
        for i in 0..<sampleCount {
            let u = Double(i) / Double(sampleCount)
            let a = fromShape(u)
            let b = toShape(u)
            poly.append(((a.0 + (b.0 - a.0) * morph) * p.spread, (a.1 + (b.1 - a.1) * morph) * p.spread))
        }

        var segLens: [Double] = []
        segLens.reserveCapacity(sampleCount)
        var perimeter = 0.0
        for i in 0..<sampleCount {
            let a = poly[i]
            let b = poly[(i + 1) % sampleCount]
            let d = hypot(b.0 - a.0, b.1 - a.1)
            segLens.append(d)
            perimeter += d
        }

        let dotCount = max(6, Int((34.0 * p.iconD).rounded()))
        let dotRadius = max(p.rMin, max(0.35, p.rDot * 1.35 * p.spread * size))
        let pulse = 1.0 + 0.02 * sin(localT * 3.1)
        let half = size * 0.5
        var idx = 0
        var acc = 0.0

        for i in 0..<dotCount {
            let target = Double(i) / Double(dotCount) * perimeter
            while idx < sampleCount - 1 && acc + segLens[idx] < target {
                acc += segLens[idx]
                idx += 1
            }
            let a = poly[idx]
            let b = poly[(idx + 1) % sampleCount]
            let frac = segLens[idx] > 0 ? min(1.0, (target - acc) / segLens[idx]) : 0.0
            let bx = (a.0 + (b.0 - a.0) * frac) * pulse
            let by = (a.1 + (b.1 - a.1) * frac) * pulse
            dots.append(Dot(
                x: half + bx * size,
                y: half + by * size,
                z: 0.0,
                r: dotRadius,
                shade: 0.1,
                alpha: 1.0
            ))
        }
    }
}

/// Renders Alma's 3D procedural particle orb at 25fps inside a lightweight Retina `Canvas`.
/// Adapts particle shade seamlessly to DiffCode's active `Theme` foreground palette.
struct AlmaParticleOrbView: View {
    var state: AlmaOrbState
    var size: CGFloat = 20
    var tint: Color? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var isHostVisible = true

    init(state: AlmaOrbState = .working, size: CGFloat = 20, tint: Color? = nil) {
        self.state = state
        self.size = size
        self.tint = tint
    }

    init(kind: AlmaOrbActivityKind, size: CGFloat = 20, tint: Color? = nil) {
        self.state = kind.state
        self.size = size
        self.tint = tint
    }

    private static func resolvedStaticColor(_ baseColor: Color, colorScheme: ColorScheme) -> Color {
        let appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        var srgbColor: NSColor?
        let resolve = {
            srgbColor = NSColor(baseColor).usingColorSpace(.sRGB)
        }
        if let appearance {
            appearance.performAsCurrentDrawingAppearance(resolve)
        } else {
            resolve()
        }
        guard let c = srgbColor else { return baseColor }
        return Color(
            .sRGB,
            red: Double(c.redComponent),
            green: Double(c.greenComponent),
            blue: Double(c.blueComponent),
            opacity: Double(c.alphaComponent)
        )
    }

    var body: some View {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || isSnapshotRender
        let paused = reduceMotion || animationsPaused || !isHostVisible
        let resolvedSize = max(12, size)
        // Resolve the dynamic NSColor once per SwiftUI render instead of 30-60x per Canvas frame
        // without subscribing to all EnvironmentValues via `@Environment(\.self)`.
        let staticBaseColor = Self.resolvedStaticColor(tint ?? Color.difText, colorScheme: colorScheme)

        TimelineView(.animation(minimumInterval: 1.0 / 25.0, paused: paused)) { context in
            let now = paused ? 0.6 : context.date.timeIntervalSinceReferenceDate
            Canvas(rendersAsynchronously: true) { ctx, canvasSize in
                let side = Double(min(canvasSize.width, canvasSize.height))
                var dots: [AlmaOrbSampler.Dot] = []
                var segments: [AlmaOrbSampler.Segment] = []
                AlmaOrbSampler.sample(
                    state: state,
                    size: side,
                    rawTime: now,
                    dots: &dots,
                    segments: &segments
                )

                for seg in segments {
                    guard seg.alpha >= 0.02 else { continue }
                    let shade = min(1.0, max(0.0, seg.shade))
                    let opacity = seg.alpha * (1.0 - shade * 0.68)
                    var path = Path()
                    path.move(to: CGPoint(x: seg.x1, y: seg.y1))
                    path.addLine(to: CGPoint(x: seg.x2, y: seg.y2))
                    ctx.stroke(
                        path,
                        with: .color(staticBaseColor.opacity(opacity)),
                        lineWidth: seg.width
                    )
                }

                for dot in dots {
                    guard dot.alpha >= 0.02 else { continue }
                    let shade = min(1.0, max(0.0, dot.shade))
                    // In Alma's NP(): near particles (`shade -> 0`) are full ink, far particles (`shade -> 1`) fade softly.
                    let contrastOpacity = dot.alpha * (colorScheme == .dark
                        ? (1.0 - shade * 0.72)
                        : (1.0 - shade * 0.78))
                    let r = dot.r
                    let rect = CGRect(x: dot.x - r, y: dot.y - r, width: r * 2.0, height: r * 2.0)
                    ctx.fill(
                        Path(ellipseIn: rect),
                        with: .color(staticBaseColor.opacity(max(0.04, contrastOpacity)))
                    )
                }
            }
        }
        .frame(width: resolvedSize, height: resolvedSize)
        .opacity(0.84)
        .almaTrackAnimationVisibility(active: !reduceMotion, isVisible: $isHostVisible)
    }
}

/// Alma's inline `.activity-orb-appear` row (`0.8s` fade-in delay when trailing an activity group) pairing the 3D orb with shimmering text.
struct AlmaActivityOrbRow: View {
    var kind: AlmaOrbActivityKind = .followingThread
    let label: String
    var delayAppear: Bool = true
    var orbSize: CGFloat = 20
    var topPadding: CGFloat = 0

    @State private var layoutExpanded: Bool
    @State private var contentOpacity: Double

    init(
        kind: AlmaOrbActivityKind = .followingThread,
        label: String,
        delayAppear: Bool = true,
        orbSize: CGFloat = 20,
        topPadding: CGFloat = 0
    ) {
        self.kind = kind
        self.label = label
        self.delayAppear = delayAppear
        self.orbSize = orbSize
        self.topPadding = topPadding
        _layoutExpanded = State(initialValue: !delayAppear)
        _contentOpacity = State(initialValue: !delayAppear ? 1.0 : 0.0)
    }

    var body: some View {
        let isExpanded = layoutExpanded || !delayAppear
        let effectiveOpacity = !delayAppear ? 1.0 : contentOpacity

        VStack(alignment: .leading, spacing: 0) {
            if isExpanded {
                HStack(spacing: 10) {
                    AlmaParticleOrbView(kind: kind, size: orbSize)
                    AlmaShimmerText(
                        text: label,
                        isActive: true,
                        font: .ui(size: 12.5, weight: .medium),
                        activeColor: .difText2,
                        inactiveColor: .difText3
                    )
                }
                .frame(height: 32)
                .padding(.top, topPadding)
                .opacity(effectiveOpacity)
                .animation(.easeOut(duration: 0.24), value: effectiveOpacity)
                .transition(.identity)
            } else {
                // Keep 0pt layout height until the idle delay elapses so brief inter-phase gaps never push & drop the timeline.
                Color.clear
                    .frame(height: 0)
            }
        }
        .task(id: delayAppear) {
            guard delayAppear, !layoutExpanded else { return }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    layoutExpanded = true
                    contentOpacity = 1.0
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            // Expand the 34pt row height WITHOUT a SwiftUI layout animation so the outer VStack never
            // vertically centers (+17pt downward bounce) inside NSHostingView while the cell grows;
            // the pre-commit observer grows the AppKit cell atomically and the scroller glides upward,
            // while only the orb row's opacity fades smoothly from 0 to 1.
            var layoutTx = Transaction(animation: nil)
            layoutTx.disablesAnimations = true
            withTransaction(layoutTx) {
                layoutExpanded = true
            }
            contentOpacity = 1.0
        }
    }
}

/// Alma's compact 2x4 `working-dot-grid` indicator (`2px` squares, `0.25s` wave delay) for inline tool execution status.
struct AlmaWorkingDots2x4: View {
    var tint: Color = .difText3

    @Environment(\.almaIsSnapshotRender) private var isSnapshotRender
    @Environment(\.almaAnimationsPaused) private var animationsPaused
    @State private var isHostVisible = true

    var body: some View {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || isSnapshotRender
        let paused = reduceMotion || animationsPaused || !isHostVisible

        TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: paused)) { context in
            let now = paused ? 0.0 : context.date.timeIntervalSinceReferenceDate
            Canvas { ctx, _ in
                let cols = 4
                let rows = 2
                let dotSide: CGFloat = 2.0
                let gap: CGFloat = 1.5
                for row in 0..<rows {
                    for col in 0..<cols {
                        let delayIndex = Double(row * cols + col)
                        // Reproduces `@keyframes workingDotBlink` (2s cycle, brief dip at 6%).
                        let phase = AlmaOrbSampler.positiveMod(now + delayIndex * 0.25, 2.0) / 2.0
                        let opacity: Double
                        if phase < 0.06 {
                            let k = phase / 0.06
                            opacity = 0.9 - (0.9 - 0.12) * k
                        } else if phase < 0.125 {
                            let k = (phase - 0.06) / 0.065
                            opacity = 0.12 + (0.9 - 0.12) * k
                        } else {
                            opacity = 0.9
                        }
                        let x = CGFloat(col) * (dotSide + gap)
                        let y = CGFloat(row) * (dotSide + gap)
                        let rect = CGRect(x: x, y: y, width: dotSide, height: dotSide)
                        ctx.fill(
                            Path(roundedRect: rect, cornerRadius: 0.5),
                            with: .color(tint.opacity(opacity))
                        )
                    }
                }
            }
        }
        .frame(width: 12.5, height: 5.5)
        .almaTrackAnimationVisibility(active: !reduceMotion, isVisible: $isHostVisible)
    }
}
