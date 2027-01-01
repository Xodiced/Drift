import Foundation

/// Overall speed limits, plus a slow mode with its own, and when they apply.
/// All rates are in KB/s.
public struct SpeedSettings: Codable, Sendable, Equatable {
    public enum Days: String, Codable, Sendable, CaseIterable { case everyDay, weekdays, weekends }
    /// What happens during the scheduled times.
    public enum Action: String, Codable, Sendable, CaseIterable { case slowMode, smartSpeed, pause }

    public var limitsDownload = false
    public var downloadLimit = 2000
    public var limitsUpload = false
    public var uploadLimit = 500

    public var slowMode = false
    public var slowDownloadLimit = 250
    public var slowUploadLimit = 50

    /// Uses the slow mode limits while other apps are using the network.
    public var smartSpeed = false
    /// Whether they are right now. Not saved.
    public var othersAreBusy = false

    /// Holds every transfer. Only the schedule turns this on; the user can end it early.
    public var isPaused = false

    public var usesSchedule = false
    public var scheduleAction = Action.slowMode
    /// Minutes after midnight. An end before the start runs into the next day.
    public var scheduleStart = 9 * 60
    public var scheduleEnd = 17 * 60
    public var scheduleDays = Days.everyDay
    /// What the schedule last asked for. Saved, so a change missed while the app
    /// was closed is caught at launch.
    private var lastScheduled: Bool?
    /// What `lastScheduled` was about.
    private var lastAction: Action?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case limitsDownload, downloadLimit, limitsUpload, uploadLimit
        case slowMode, slowDownloadLimit, slowUploadLimit, smartSpeed, isPaused
        case usesSchedule, scheduleAction, scheduleStart, scheduleEnd, scheduleDays, lastScheduled, lastAction
    }

    /// Settings saved by older versions lack the newer values, which then keep their defaults.
    public init(from decoder: Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func load<T: Decodable>(_ value: inout T, _ key: CodingKeys) throws {
            value = try saved.decodeIfPresent(T.self, forKey: key) ?? value
        }
        try load(&limitsDownload, .limitsDownload)
        try load(&downloadLimit, .downloadLimit)
        try load(&limitsUpload, .limitsUpload)
        try load(&uploadLimit, .uploadLimit)
        try load(&slowMode, .slowMode)
        try load(&slowDownloadLimit, .slowDownloadLimit)
        try load(&slowUploadLimit, .slowUploadLimit)
        try load(&smartSpeed, .smartSpeed)
        try load(&isPaused, .isPaused)
        try load(&usesSchedule, .usesSchedule)
        try load(&scheduleAction, .scheduleAction)
        try load(&scheduleStart, .scheduleStart)
        try load(&scheduleEnd, .scheduleEnd)
        try load(&scheduleDays, .scheduleDays)
        lastScheduled = try saved.decodeIfPresent(Bool.self, forKey: .lastScheduled)
        // Before there was a choice, the schedule was always about slow mode.
        lastAction = try saved.decodeIfPresent(Action.self, forKey: .lastAction)
            ?? (lastScheduled == nil ? nil : .slowMode)
    }

    /// Whether smart speed is holding Drift back at the moment.
    public var isYielding: Bool { smartSpeed && othersAreBusy && !slowMode }

    /// Limits in force, in bytes per second. 0 is unlimited.
    public var download: Int { bytes(limitsDownload, downloadLimit, slowDownloadLimit) }
    public var upload: Int { bytes(limitsUpload, uploadLimit, slowUploadLimit) }

    private func bytes(_ isLimited: Bool, _ limit: Int, _ slow: Int) -> Int {
        // Going slow never makes things faster than the everyday limit.
        let isSlow = slowMode || isYielding
        let rate = isSlow ? (isLimited ? min(limit, slow) : slow) : (isLimited ? limit : 0)
        return isSlow || isLimited ? max(rate, 1) * 1000 : 0
    }

    /// Turns the scheduled action on or off when a start or end time is crossed.
    /// In between, a change the user makes by hand stands.
    public mutating func followSchedule(at date: Date, calendar: Calendar = .current) {
        if !usesSchedule || scheduleAction != lastAction {
            // End what the schedule started before it was turned off or changed.
            if lastScheduled == true, let lastAction { set(lastAction, false) }
            lastScheduled = nil
            lastAction = nil
        }
        guard usesSchedule else { return }
        let scheduled = isScheduled(at: date, calendar: calendar)
        if scheduled != lastScheduled {
            set(scheduleAction, scheduled)
            lastScheduled = scheduled
            lastAction = scheduleAction
        }
    }

    private mutating func set(_ action: Action, _ on: Bool) {
        switch action {
        case .slowMode: slowMode = on
        case .smartSpeed: smartSpeed = on
        case .pause: isPaused = on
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
