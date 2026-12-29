import Foundation

/// One entry of the Library's date filter: a year, one month of a year, or "no capture date". A period is the SAME half-open UTC interval the
/// search box's `date:2023` / `date:2023-03` means (`SearchQuery.datePeriod`), so a bucket and the matching `date:` query always agree.
/// Capture dates are stored as the camera's wall-clock time read as UTC (see `MetadataScanner`), so UTC is the right calendar here too.
enum DateBucket: Hashable, Sendable {
    case year(Int)
    case month(year: Int, month: Int)
    case unknown

    /// The `date:` search term for this bucket (nil for `.unknown`).
    var searchTerm: String? {
        switch self {
        case .year(let year): return String(format: "%04d", year)
        case .month(let year, let month): return String(format: "%04d-%02d", year, month)
        case .unknown: return nil
        }
    }

    /// Whether a photo with this capture date (epoch seconds, nil = no date) is in the bucket.
    func matches(captureDate: Double?) -> Bool {
        guard let term = searchTerm else { return captureDate == nil }
        guard let date = captureDate, let period = SearchQuery.datePeriod(term) else { return false }
        return date >= period.start && date < period.end
    }

    /// The month's name in `locale`. The calendar MUST be given a locale: `Calendar(identifier:)` alone has none and answered "M08" for
    /// August (seen live in the Date pop-up).
    static func monthName(_ month: Int, locale: Locale = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return calendar.monthSymbols[min(max(month, 1), 12) - 1]
    }

    var title: String { title(locale: .current) }

    func title(locale: Locale) -> String {
        switch self {
        case .year(let year): return String(year)
        case .month(let year, let month): return "\(Self.monthName(month, locale: locale)) \(year)"
        case .unknown: return "No Date"
        }
    }
}

/// The year / month counts the Library's date pop-up shows, built from the photos in the current scope and their cached camera data.
/// Pure: no database, no UI. Newest year first, months newest first, so the menu opens on the recent photos.
struct DateBuckets: Equatable, Sendable {
    struct Month: Equatable, Sendable { var month: Int; var count: Int }
    struct Year: Equatable, Sendable { var year: Int; var count: Int; var months: [Month] }

    var years: [Year] = []
    /// Photos with no capture date (not read yet, or none in the file).
    var unknownCount = 0

    var isEmpty: Bool { years.isEmpty && unknownCount == 0 }
    /// Whether any photo has a date at all (the pop-up is offered only then).
    var hasDates: Bool { !years.isEmpty }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    /// Every photo counts once (a virtual copy is a photo row of its own, as in the grid; its camera data is its master's).
    static func build(photos: [Photo], metadataByPhotoID: [Int64: PhotoMetadata], isCancelled: () -> Bool = { false }) -> DateBuckets {
        var perMonth: [Int: [Int: Int]] = [:]
        var unknown = 0
        for (index, photo) in photos.enumerated() {
            if index % 4096 == 0, isCancelled() { return DateBuckets() }
            guard let id = photo.id, let seconds = metadataByPhotoID[id]?.captureDate, seconds.isFinite else { unknown += 1; continue }
            let parts = utc.dateComponents([.year, .month], from: Date(timeIntervalSince1970: seconds))
            guard let year = parts.year, let month = parts.month else { unknown += 1; continue }
            perMonth[year, default: [:]][month, default: 0] += 1
        }
        let years = perMonth.keys.sorted(by: >).map { year -> Year in
            let months = (perMonth[year] ?? [:]).keys.sorted(by: >).map { Month(month: $0, count: perMonth[year]?[$0] ?? 0) }
            return Year(year: year, count: months.reduce(0) { $0 + $1.count }, months: months)
        }
        return DateBuckets(years: years, unknownCount: unknown)
    }

    /// The count a bucket shows (0 when it has no photos in this scope).
    func count(for bucket: DateBucket) -> Int {
        switch bucket {
        case .unknown: return unknownCount
        case .year(let year): return years.first { $0.year == year }?.count ?? 0
        case .month(let year, let month): return years.first { $0.year == year }?.months.first { $0.month == month }?.count ?? 0
        }
    }
}
