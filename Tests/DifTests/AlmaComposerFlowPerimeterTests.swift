import Foundation
import XCTest
@testable import DifKit

final class AlmaComposerFlowPerimeterTests: XCTestCase {
    func testTotalLengthMatchesAnalyticalPerimeter() {
        let size = CGSize(width: 1100, height: 120)
        let r: CGFloat = 16
        let expected = 2.0 * (1100.0 - 32.0) + 2.0 * (120.0 - 32.0) + 2.0 * Double.pi * 16.0
        XCTAssertEqual(
            AlmaComposerFlowPerimeter.totalLength(size: size, cornerRadius: r),
            expected,
            accuracy: 1e-6
        )
    }

    func testPointRelativeToCenterWrapsSeamlesslyAndMovesUniformly() {
        let size = CGSize(width: 1100, height: 120)
        let r: CGFloat = 16
        let p0 = AlmaComposerFlowPerimeter.pointRelativeToCenter(progress: 0.0, size: size, cornerRadius: r)
        let p1 = AlmaComposerFlowPerimeter.pointRelativeToCenter(progress: 1.0, size: size, cornerRadius: r)
        let pNeg = AlmaComposerFlowPerimeter.pointRelativeToCenter(progress: -1.0, size: size, cornerRadius: r)

        XCTAssertEqual(p0.x, p1.x, accuracy: 1e-4)
        XCTAssertEqual(p0.y, p1.y, accuracy: 1e-4)
        XCTAssertEqual(p0.x, pNeg.x, accuracy: 1e-4)
        XCTAssertEqual(p0.y, pNeg.y, accuracy: 1e-4)

        // Small steps along straight top edge vs straight right edge should have identical arc displacement.
        let step = 0.005
        let total = AlmaComposerFlowPerimeter.totalLength(size: size, cornerRadius: r)
        let expectedStepDistance = step * total

        let topA = AlmaComposerFlowPerimeter.pointRelativeToCenter(progress: 0.15, size: size, cornerRadius: r)
        let topB = AlmaComposerFlowPerimeter.pointRelativeToCenter(progress: 0.15 + step, size: size, cornerRadius: r)
        let topDist = hypot(topB.x - topA.x, topB.y - topA.y)
        XCTAssertEqual(topDist, expectedStepDistance, accuracy: 1e-2)

        // Mid-right edge progress: (sw + arc + sh/2) / total
        let sw = 1100.0 - 32.0
        let arc = 0.5 * Double.pi * 16.0
        let sh = 120.0 - 32.0
        let rightMidU = (sw + arc + sh * 0.5) / total
        let rightA = AlmaComposerFlowPerimeter.pointRelativeToCenter(progress: rightMidU - step * 0.5, size: size, cornerRadius: r)
        let rightB = AlmaComposerFlowPerimeter.pointRelativeToCenter(progress: rightMidU + step * 0.5, size: size, cornerRadius: r)
        let rightDist = hypot(rightB.x - rightA.x, rightB.y - rightA.y)
        XCTAssertEqual(rightDist, expectedStepDistance, accuracy: 1e-2)
    }

    func testGradientStopLocationsAreStrictlyMonotonicAcrossFullCycle() {
        let sizes = [
            CGSize(width: 1100, height: 120),
            CGSize(width: 340, height: 50),
            CGSize(width: 200, height: 200),
        ]
        let offsets = [0.09, 0.17, 0.24, 0.285, 0.36]

        for size in sizes {
            for step in 0..<120 {
                let tailStart = Double(step) / 120.0 - 0.24
                let (_, locations) = AlmaComposerFlowPerimeter.gradientStopLocations(
                    tailStartProgress: tailStart,
                    arcOffsets: offsets,
                    size: size,
                    cornerRadius: 16
                )
                XCTAssertEqual(locations.count, offsets.count)
                var prev = 0.0
                for loc in locations {
                    XCTAssertGreaterThan(loc, prev)
                    XCTAssertLessThan(loc, 1.0)
                    prev = loc
                }
            }
        }
    }

    func testFlowStateResolutionPriority() {
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: true, pendingInputKind: .approval, isFocused: true, isDropTargeted: true),
            .dropTargeted
        )
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: true, pendingInputKind: .question, isFocused: true, isDropTargeted: false),
            .waitingInput
        )
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: true, pendingInputKind: nil, isFocused: false, isDropTargeted: false),
            .running
        )
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: false, pendingInputKind: nil, isFocused: true, isDropTargeted: false),
            .focused
        )
        XCTAssertEqual(
            AlmaComposerFlowState.resolve(isRunning: false, pendingInputKind: nil, isFocused: false, isDropTargeted: false),
            .idle
        )
    }
}
