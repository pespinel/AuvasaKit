import Foundation

/// Transit time for AUVASA: every schedule computation goes through here, so results do not depend
/// on the device's time zone, locale or calendar (Buddhist, Japanese...).
///
/// GTFS times are seconds from "noon minus 12 hours" of the service day, which is midnight except
/// on daylight saving days, and they can exceed 24:00:00 for trips that run past midnight. A moment
/// in time can therefore belong to two service days: today's, and yesterday's late trips.
public enum TransitClock {
    /// The agency's time zone (agency.txt). Every Apple platform ships it, so there is no fallback.
    public static let timeZone = TimeZone(identifier: "Europe/Madrid")! // swiftlint:disable:this force_unwrapping

    /// Gregorian calendar in the agency's time zone
    public static let calendar: Foundation.Calendar = {
        var calendar = Foundation.Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }()

    /// The longest GTFS time AUVASA uses is under 28:00:00; yesterday's service is looked at only
    /// while it can still have trips running.
    static let longestServiceDay: TimeInterval = 30 * 3_600

    /// The service day (its start, at midnight in Madrid) that `date` falls on
    public static func serviceDay(containing date: Date) -> Date {
        calendar.startOfDay(for: date)
    }

    /// The service days whose trips can be running at `date`: today's and, while its late trips
    /// can still run, yesterday's. Most recent first.
    public static func activeServiceDays(at date: Date) -> [Date] {
        let today = serviceDay(containing: date)
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today) else { return [today] }
        if date.timeIntervalSince(referenceTime(of: yesterday)) < longestServiceDay {
            return [today, yesterday]
        }
        return [today]
    }

    /// "Noon minus 12 hours" of a service day: the origin of its GTFS times
    public static func referenceTime(of serviceDay: Date) -> Date {
        let noon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: serviceDay) ?? serviceDay
        return noon.addingTimeInterval(-12 * 3_600)
    }

    /// The moment a GTFS time ("HH:MM:SS", may exceed 24h) refers to on a service day
    public static func date(gtfsTime: String, serviceDay: Date) -> Date? {
        guard let seconds = TimeUtils.parseGTFSTime(gtfsTime) else { return nil }
        return referenceTime(of: serviceDay).addingTimeInterval(TimeInterval(seconds))
    }

    /// The GTFS time ("HH:MM:SS", may exceed 24h) of a moment, relative to a service day.
    /// Negative offsets clamp to 00:00:00.
    public static func gtfsTime(of date: Date, serviceDay: Date) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(referenceTime(of: serviceDay)).rounded(.down)))
        return TimeUtils.formatGTFSTime(seconds)
    }

    /// GTFS service date ("yyyyMMdd") of a service day
    public static func serviceDateString(_ serviceDay: Date) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: serviceDay)
        return String(format: "%04d%02d%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    /// Parses a GTFS service date ("yyyyMMdd") to the start of that day in Madrid
    public static func serviceDay(fromDateString string: String) -> Date? {
        guard string.count == 8, let value = Int(string) else { return nil }
        var components = DateComponents()
        components.year = value / 10_000
        components.month = (value / 100) % 100
        components.day = value % 100
        return calendar.date(from: components)
    }

    /// Weekday of a service day, 1 = Sunday ... 7 = Saturday (GTFS calendar columns)
    public static func weekday(of serviceDay: Date) -> Int {
        calendar.component(.weekday, from: serviceDay)
    }
}
