import XCTest
@testable import PhotoApp

final class SmartPreviewFeatureGateTests: XCTestCase {
    /// The whole matrix, written out: feature -> (gated for a non-RAW preview, gated for a RAW preview).
    private let expected: [SmartPreviewFeature: (nonRaw: Bool, raw: Bool)] = [
        .rawNativeControls: (false, true),
        .rawWhiteBalanceEyedropper: (false, true),
        .retouchPlacement: (true, true),
        .detectDust: (true, true),
        .subjectMask: (true, true),
        .depthMask: (true, true),
        .protectSkin: (true, true),
        .autoStraighten: (true, true),
        .autoUpright: (true, true),
        .autoCrop: (true, true),
        .enhance: (true, true),
        .export: (true, true),
        .merge: (true, true)
    ]

    func testTableCoversEveryFeatureAndTheExpectationIsComplete() {
        XCTAssertEqual(Set(SmartPreviewFeatureGate.rules.keys), Set(SmartPreviewFeature.allCases))
        XCTAssertEqual(Set(expected.keys), Set(SmartPreviewFeature.allCases), "a new feature needs a row in this test")
    }

    func testMatrixOnAPreview() {
        for feature in SmartPreviewFeature.allCases {
            let row = expected[feature]
            XCTAssertEqual(SmartPreviewFeatureGate.reason(for: feature, source: .smartPreview, isRaw: false) != nil, row?.nonRaw, "\(feature) non-RAW")
            XCTAssertEqual(SmartPreviewFeatureGate.reason(for: feature, source: .smartPreview, isRaw: true) != nil, row?.raw, "\(feature) RAW")
        }
    }

    func testNothingIsEverGatedOnTheOriginal() {
        for feature in SmartPreviewFeature.allCases {
            for isRaw in [false, true] {
                XCTAssertNil(SmartPreviewFeatureGate.reason(for: feature, source: .original, isRaw: isRaw), "\(feature)")
                XCTAssertTrue(SmartPreviewFeatureGate.isAvailable(feature, source: .original, isRaw: isRaw))
            }
        }
    }

    func testEveryReasonSaysTheOriginalIsNeeded() {
        for feature in SmartPreviewFeature.allCases {
            let reason = SmartPreviewFeatureGate.reason(for: feature, source: .smartPreview, isRaw: true)
            XCTAssertTrue(reason?.contains("needs the original") == true, "\(feature)")
            XCTAssertTrue(reason?.contains(feature.title) == true)
        }
    }
}
