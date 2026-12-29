import Foundation

/// Overall speed limits, plus a slow mode with its own. All rates are in KB/s.
public struct SpeedSettings: Codable, Sendable, Equatable {
    public enum Days: String, Codable, Sendable, CaseIterable { case everyDay, weekdays, weekends }

    public var limitsDownload = false
    public var downloadLimit = 2000
    public var limitsUpload = false
    public var uploadLimit = 500

    public var slowMode = false
    public var slowDownloadLimit = 250
    public var slowUploadLimit = 50

    public var usesSchedule = false
    /// Minutes after midnight. An end before the start runs into the next day.
    public var scheduleStart = 9 * 60
    public var scheduleEnd = 17 * 60
    public var scheduleDays = Days.everyDay
    /// What the schedule last asked for. Saved, so a change missed while the app
    /// was closed is caught at launch.
    private var lastScheduled: Bool?

    public init() {}

    /// Limits in force, in bytes per second. 0 is unlimited.
    public var download: Int { bytes(limitsDownload, downloadLimit, slowDownloadLimit) }
    public var upload: Int { bytes(limitsUpload, uploadLimit, slowUploadLimit) }

    private func bytes(_ isLimited: Bool, _ limit: Int, _ slow: Int) -> Int {
        // Slow mode never makes things faster than the everyday limit.
        let rate = slowMode ? (isLimited ? min(limit, slow) : slow) : (isLimited ? limit : 0)
        return slowMode || isLimited ? max(rate, 1) * 1000 : 0
    }

    /// Turns slow mode on or off when the schedule crosses a start or end time.
    /// In between, a change the user makes by hand stands.
    public mutating func followSchedule(at date: Date, calendar: Calendar = .current) {
        guard usesSchedule else {
            if lastScheduled == true { slowMode = false }
            lastScheduled = nil
            return
        }
        let scheduled = isScheduled(at: date, calendar: calendar)
        if scheduled != lastScheduled {
            slowMode = scheduled
            lastScheduled = scheduled
        }
    }

    func isScheduled(at date: Date, calendar: Calendar) -> Bool {
        let parts = calendar.dateComponents([.hour, .minute, .weekday], from: date)
        let minute = parts.hour! * 60 + parts.minute!
        let today = parts.weekday! // 1 is Sunday
        if scheduleStart < scheduleEnd {
            return includes(today) && minute >= scheduleStart && minute < scheduleEnd
        }
        // Overnight: the early hours belong to the day the period started.
        let yesterday = today == 1 ? 7 : today - 1
        return (includes(today) && minute >= scheduleStart) || (includes(yesterday) && minute < scheduleEnd)
    }

    private func includes(_ weekday: Int) -> Bool {
        let isWeekend = weekday == 1 || weekday == 7
        return switch scheduleDays {
        case .everyDay: true
        case .weekdays: !isWeekend
        case .weekends: isWeekend
        }
    }
}
