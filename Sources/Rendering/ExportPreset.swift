import Foundation

/// A named, saved set of export options (the Export sheet's "Preset" pop-up). App-level like the remembered last-used settings: it lives
/// in `UserDefaults`, never in the catalog (a catalog restore must not roll presets back).
///
/// `settings` is the whole `ExportSettings` (format, quality, resize, file-name template, colour space, metadata policy, sharpening,
/// watermark, keyword/info switches, size limit, dynamic range) and reuses its schema-tolerant `Codable` unchanged, so a preset written by
/// one build survives a newer or older one field by field. Two things can never be in a preset: `kind` (that decoder forces `.rendered`, so a
/// preset can never arm "Original copy", which keeps the GPS) and the destination folder (not part of `ExportSettings` at all).
struct ExportPreset: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var settings: ExportSettings
}

/// Why a typed preset name cannot be used, or the clean name when it can.
enum ExportPresetNaming {
    enum Verdict: Equatable {
        case ok(String)
        case empty
        case duplicate
        case tooMany
    }

    /// The most presets kept (a sanity cap on a pop-up menu, not a measured limit).
    static let maximumCount = 50

    /// `existing` is the current list; `renaming` is the preset being renamed (its own name is not a duplicate of itself).
    /// Identity is `KeywordName`'s: normalized, then lower-cased and NFC, so "Web" and "web " are the same name.
    static func verdict(for typed: String, existing: [ExportPreset], renaming: UUID? = nil) -> Verdict {
        guard let name = KeywordName.normalize(typed) else { return .empty }
        let key = KeywordName.key(for: name)
        if existing.contains(where: { $0.id != renaming && KeywordName.key(for: $0.name) == key }) { return .duplicate }
        if renaming == nil, existing.count >= maximumCount { return .tooMany }
        return .ok(name)
    }

    /// One line for the sheet when a name was refused.
    static func message(for verdict: Verdict) -> String? {
        switch verdict {
        case .ok: return nil
        case .empty: return "Type a name for the preset."
        case .duplicate: return "A preset with that name already exists."
        case .tooMany: return "You can keep at most \(maximumCount) presets. Delete one first."
        }
    }
}

/// The saved presets, one JSON array in `UserDefaults`. Tests must pass an isolated suite: the test host is the real app, so `.standard`
/// there is the real app's preferences.
struct ExportPresetStore {
    static let key = "exportPresets.v1"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// The saved presets in saved order. An unreadable value is an empty list; one unreadable entry is dropped and the rest still load
    /// (each entry decodes on its own). Entries with a blank or repeated name are dropped too, so the list always satisfies the naming rule.
    func load() -> [ExportPreset] {
        guard let data = defaults.data(forKey: Self.key),
              let entries = try? JSONDecoder().decode([Lossy].self, from: data) else { return [] }
        var kept: [ExportPreset] = []
        for case let preset? in entries.map(\.preset) {
            guard case .ok = ExportPresetNaming.verdict(for: preset.name, existing: kept) else { continue }
            var clean = preset
            clean.name = KeywordName.normalize(preset.name) ?? preset.name
            kept.append(clean)
            if kept.count == ExportPresetNaming.maximumCount { break }
        }
        return kept
    }

    func save(_ presets: [ExportPreset]) {
        guard let data = try? JSONEncoder().encode(Array(presets.prefix(ExportPresetNaming.maximumCount))) else { return }
        defaults.set(data, forKey: Self.key)
    }

    /// Decodes one array element, or nil when that element is malformed.
    private struct Lossy: Decodable {
        let preset: ExportPreset?
        init(from decoder: Decoder) throws { preset = try? ExportPreset(from: decoder) }
    }
}
