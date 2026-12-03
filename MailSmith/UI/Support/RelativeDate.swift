import Foundation

/// The date column of the thread list: as short as it can be while still
/// saying when. Pure, so it can be tested with a fixed clock.
enum RelativeDate {
    /// Today → the time; yesterday → "Yesterday"; the last week → the weekday;
    /// this year → "Nov 3"; older → a short numeric date.
    static func string(for date: Date, now: Date = Date(), calendar: Calendar = .current,
                       locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale

        let startOfToday = calendar.startOfDay(for: now)
        let startOfThatDay = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: startOfThatDay, to: startOfToday).day ?? 0

        if days <= 0 {
            // Today, or a clock-skewed message from "the future".
            if days < 0 {
                formatter.setLocalizedDateFormatFromTemplate("MMMd")
            } else {
                formatter.dateStyle = .none
                formatter.timeStyle = .short
            }
            return formatter.string(from: date)
        }
        if days == 1 { return "Yesterday" }
        if days < 7 {
            formatter.setLocalizedDateFormatFromTemplate("EEEE")
            return formatter.string(from: date)
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            formatter.setLocalizedDateFormatFromTemplate("MMMd")
            return formatter.string(from: date)
        }
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter.string(from: date)
    }

    /// The full date shown in a message header.
    static func full(_ date: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
