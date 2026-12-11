import XCTest
import simd
@testable import PhotoApp

final class FocusStackChainTests: XCTestCase {
    private func scale(_ detTarget: Float) -> simd_float3x3 {
        let s = detTarget.squareRoot()
        return simd_float3x3(columns: (SIMD3(s, 0, 0), SIMD3(0, s, 0), SIMD3(0, 0, 1)))
    }

    func testHappyPathComposesOutwardFromTheReference() throws {
        let steps = [
            FocusStackChain.Step(frame: 0, neighbour: 1, homography: scale(0.81)),
            FocusStackChain.Step(frame: 2, neighbour: 1, homography: scale(1.21)),
        ]
        let result = try FocusStackChain.composeAll(frameCount: 3, steps: steps, width: 100, height: 80).get()
        XCTAssertEqual(result[1], matrix_identity_float3x3)
        XCTAssertEqual(result[0].columns.0.x, 0.9, accuracy: 1e-5)
        XCTAssertEqual(result[2].columns.1.y, 1.1, accuracy: 1e-5)
    }

    /// A scale and a translation do NOT commute, so this pins the order `toReference[neighbour] * homography`: frame 1 maps to the reference by a
    /// 2x scale, frame 0 maps onto frame 1 by a translation of (10, 5), so frame 0 reaches the reference translated by (20, 10) (the swapped
    /// order would give (10, 5)).
    func testTheCompositionOrderIsNeighbourThenStep() throws {
        let twice = simd_float3x3(columns: (SIMD3(2, 0, 0), SIMD3(0, 2, 0), SIMD3(0, 0, 1)))
        let shift = simd_float3x3(columns: (SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(10, 5, 1)))
        let steps = [
            FocusStackChain.Step(frame: 1, neighbour: 2, homography: twice),
            FocusStackChain.Step(frame: 0, neighbour: 1, homography: shift),
        ]
        let result = try FocusStackChain.composeAll(frameCount: 3, steps: steps, width: 100, height: 80).get()
        XCTAssertEqual(result[0].columns.2.x, 20, accuracy: 1e-4)
        XCTAssertEqual(result[0].columns.2.y, 10, accuracy: 1e-4)
        XCTAssertEqual(result[0].columns.0.x, 2, accuracy: 1e-5)
    }

    /// Each step (determinant 0.15) is plausible alone; the chain's 0.0225 is below the 0.04 floor.
    func testTwoPlausibleStepsWhoseCompositionIsNotAreRefusedNamingTheFrame() {
        let step = scale(0.15)
        XCTAssertTrue(FeatureMatcher.isPlausible(step, width: 100, height: 80))
        let steps = [
            FocusStackChain.Step(frame: 1, neighbour: 2, homography: step),
            FocusStackChain.Step(frame: 0, neighbour: 1, homography: step),
        ]
        XCTAssertEqual(FocusStackChain.composeAll(frameCount: 3, steps: steps, width: 100, height: 80), .failure(.implausible(frameIndex: 0)))
    }

    func testTheDriftedMessage() {
        let text = PhotoMergeError.alignmentDrifted("b.jpg").errorDescription
        XCTAssertEqual(text, "Couldn't align \"b.jpg\": the frames drifted too far apart. If the camera was on a tripod, turn off Auto-align.")
    }
}
