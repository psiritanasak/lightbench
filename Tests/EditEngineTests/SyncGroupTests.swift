import XCTest
@testable import PhotoApp

final class SyncGroupTests: XCTestCase {
    /// A state in which EVERY `EditState` field differs from its default, built from the encoded JSON and NOT from the groups, so a field a
    /// group misses (or that was moved to `neverCarried` by mistake) still differs and the equivalence test can see it.
    private func busyState(_ seed: Double) throws -> EditState {
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(EditState())) as? [String: Any])
        let curve: [[String: Double]] = [["x": 0, "y": 0], ["x": 0.5, "y": 0.5 + seed * 0.05], ["x": 1, "y": 1]]
        for (key, value) in dict {
            if let number = value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() { dict[key] = !number.boolValue }
                else if CFNumberIsFloatType(number) { dict[key] = number.doubleValue + seed * 0.1 + 0.05 }
                else { dict[key] = (number.intValue + 1) % 4 }
            } else if value is String {
                dict[key] = "x\(seed)"
            }
        }
        for key in ["toneCurvePoints", "toneCurvePointsRed", "toneCurvePointsGreen", "toneCurvePointsBlue"] { dict[key] = curve }
        dict["pointColors"] = [try JSONSerialization.jsonObject(with: JSONEncoder().encode(PointColor()))]
        dict["redEyePoints"] = [["x": 0.3, "y": 0.3]]
        dict["rawWhiteBalanceNeutralPoints"] = [["x": 0.5, "y": 0.5]]
        dict["styleSkinMaskPNG"] = "AAAA"
        dict["styleSkinMaskRevision"] = 1
        var state = try JSONDecoder().decode(EditState.self, from: JSONSerialization.data(withJSONObject: dict))
        state.masks = [Mask(kind: .radial)]
        state.retouchSpots = [RetouchSpot()]
        return state
    }

    func testTheBusyStateReallyChangesEveryField() throws {
        let busy = try busyState(1), plain = EditState()
        let labels = Mirror(reflecting: plain).children.compactMap(\.label)
        let unchanged = zip(Mirror(reflecting: busy).children, Mirror(reflecting: plain).children)
            .filter { "\($0.0.value)" == "\($0.1.value)" }.compactMap { $0.0.label }
        XCTAssertEqual(unchanged, [], "every one of the \(labels.count) fields must differ, or the equivalence test is vacuous for it")
    }

    func testDefaultGroupsEqualTheOldPasteBehaviour() throws {
        for seed in [1.0, 2.0, 3.0] {
            let source = try busyState(seed)
            let target = try busyState(seed + 5)
            XCTAssertEqual(source.syncing(SyncGroup.defaultOn, onto: target), source.applyingPreset(onto: target), "seed \(seed)")
            XCTAssertEqual(source.syncing(SyncGroup.defaultOn, onto: .identity), source.applyingPreset(onto: .identity), "seed \(seed)")
        }
    }

    func testOnlyTheTickedGroupsAreCopied() throws {
        let source = try busyState(1), target = EditState()
        let merged = source.syncing([.light], onto: target)
        XCTAssertEqual(merged.exposureEV, source.exposureEV)
        XCTAssertEqual(merged.vibrance, target.vibrance, "Color was not ticked")
        XCTAssertEqual(merged.lookID, target.lookID)
        XCTAssertEqual(merged.straightenAngle, target.straightenAngle)
        XCTAssertEqual(source.syncing([], onto: target), target, "nothing ticked changes nothing")
    }

    func testPointColorCalibrationAndGeometryAreOptIn() throws {
        let source = try busyState(1), target = EditState()
        XCTAssertEqual(source.syncing(SyncGroup.defaultOn, onto: target).pointColors, [])
        XCTAssertFalse(CalibrationMath.isActive(source.syncing(SyncGroup.defaultOn, onto: target)))
        XCTAssertEqual(source.syncing([.pointColor], onto: target).pointColors, source.pointColors)
        XCTAssertTrue(CalibrationMath.isActive(source.syncing([.calibration], onto: target)))
        XCTAssertEqual(source.syncing([.geometry], onto: target).straightenAngle, source.straightenAngle)
    }

    func testNeverCarriedFieldsStayWithTheTargetEvenWithEveryGroupTicked() throws {
        let source = try busyState(1), target = try busyState(7)
        let merged = source.syncing(Set(SyncGroup.allCases), onto: target)
        XCTAssertEqual(merged.masks, target.masks)
        XCTAssertEqual(merged.redEyePoints, target.redEyePoints)
        XCTAssertEqual(merged.boostAmount, target.boostAmount)
        XCTAssertEqual(merged.rawDecoderVersionPin, target.rawDecoderVersionPin)
    }

    func testEveryEditStateFieldIsInExactlyOneGroupOrNeverCarried() {
        let all = Set(Mirror(reflecting: EditState()).children.compactMap(\.label))
        var seen = Set<String>()
        for group in SyncGroup.allCases {
            for field in group.fields {
                XCTAssertTrue(all.contains(field.name), "\(field.name) is not an EditState field")
                XCTAssertTrue(seen.insert(field.name).inserted, "\(field.name) is in more than one group")
            }
        }
        XCTAssertTrue(SyncGroup.neverCarried.isSubset(of: all), "neverCarried names a field that does not exist: \(SyncGroup.neverCarried.subtracting(all))")
        XCTAssertEqual(seen.intersection(SyncGroup.neverCarried), [], "a field is both grouped and never carried")
        XCTAssertEqual(all.subtracting(seen).subtracting(SyncGroup.neverCarried), [], "a new EditState field must join a SyncGroup or SyncGroup.neverCarried")
    }
}

/// The Paste plumbing: the chosen groups reach the merge, and the default is the old behaviour.
final class SyncGroupPasteTests: XCTestCase {
    func testDecideUsesTheChosenGroupsAndDefaultsToTheOldPaste() {
        var source = EditState(); source.exposureEV = 1; source.vibrance = 0.4
        let target = EditState()
        XCTAssertEqual(PasteSettingsPlan.decide(source: source, existing: .decoded(target)), .write(source.applyingPreset(onto: target)))
        guard case .write(let onlyLight) = PasteSettingsPlan.decide(source: source, existing: .decoded(target), groups: [.light]) else { return XCTFail("expected a write") }
        XCTAssertEqual(onlyLight.exposureEV, 1)
        XCTAssertEqual(onlyLight.vibrance, 0, "Color was not ticked")
        XCTAssertEqual(PasteSettingsPlan.decide(source: source, existing: .decoded(target), groups: []), .unchanged)
    }

    @MainActor
    func testTheModelStartsWithTheDefaultGroups() {
        XCTAssertEqual(PasteSettingsModel().syncGroups, SyncGroup.defaultOn)
    }

    func testTheChoiceIsRememberedAndUnknownNamesAreDropped() throws {
        let name = "SyncPrefs-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let prefs = AppPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        XCTAssertEqual(SyncGroup.stored(prefs), SyncGroup.defaultOn, "never set = the old whole-look paste")
        SyncGroup.store([.light, .calibration], prefs)
        XCTAssertEqual(SyncGroup.stored(prefs), [.light, .calibration])
        SyncGroup.store([], prefs)
        XCTAssertEqual(SyncGroup.stored(prefs), [], "none ticked is remembered, not treated as first run")
        prefs.pasteSyncGroups = ["light", "someFutureGroup"]
        XCTAssertEqual(SyncGroup.stored(prefs), [.light])
    }
}
