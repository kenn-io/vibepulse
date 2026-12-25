import Foundation

struct UsageDateContext: Sendable {
  let now: Date
  let timeZone: TimeZone
  let calendar: Calendar
  let todayKey: String
  private(set) var usageWindowStartKey: String
  let startOfToday: Date
  let startOfNextDay: Date
  let includeAutomated: Bool
  let cancellation: RefreshCancellation?
  // Captured once per refresh so every request in it reaches the same backend.
  let serverURL: String
  let serverToken: String
  let agentsviewPath: String
  private(set) var includesYear: Bool
  let yearStart: Date
  let yearEnd: Date

  init(
    now: Date = Date(), timeZone: TimeZone = .autoupdatingCurrent, includesYear: Bool = false,
    includeAutomated: Bool = true, serverURL: String = "", serverToken: String = "",
    agentsviewPath: String = "", cancellation: RefreshCancellation? = nil
  ) {
    let capturedTimeZone = TimeZone(identifier: timeZone.identifier) ?? timeZone
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = capturedTimeZone
    let startOfToday = calendar.startOfDay(for: now)
    guard
      let startOfNextDay = calendar.date(
        byAdding: .day,
        value: 1, to: startOfToday),
      let recentWindowStart = calendar.date(
        byAdding: .day,
        value: -29, to: startOfToday),
      let month = calendar.dateInterval(of: .month, for: now),
      let yearStart = calendar.date(byAdding: .month, value: -11, to: month.start)
    else {
      preconditionFailure("Unable to calculate usage date bounds")
    }

    self.includeAutomated = includeAutomated
    self.serverURL = serverURL
    self.serverToken = serverToken
    self.agentsviewPath = agentsviewPath
    self.cancellation = cancellation
    self.now = now
    self.timeZone = capturedTimeZone
    self.calendar = calendar
    self.todayKey = DateHelper.dateKey(for: now, in: capturedTimeZone)
    self.usageWindowStartKey = DateHelper.dateKey(
      for: includesYear ? yearStart : recentWindowStart, in: capturedTimeZone)
    self.startOfToday = startOfToday
    self.startOfNextDay = startOfNextDay
    self.includesYear = includesYear
    self.yearStart = yearStart
    self.yearEnd = month.end
  }

  func includingYear() -> UsageDateContext {
    var context = self
    context.includesYear = true
    context.usageWindowStartKey = DateHelper.dateKey(for: yearStart, in: timeZone)
    return context
  }
}

enum DateHelper {
  private static let dateFormatters: NSCache<NSString, DateFormatter> = {
    let cache = NSCache<NSString, DateFormatter>()
    cache.countLimit = 32
    return cache
  }()

  static func dateKey(for date: Date) -> String {
    dateKey(for: date, in: .autoupdatingCurrent)
  }

  static func dateKey(for date: Date, in timeZone: TimeZone) -> String {
    makeDateFormatter(format: "yyyy-MM-dd", timeZone: timeZone).string(from: date)
  }

  static func date(fromKey key: String) -> Date? {
    date(fromKey: key, in: .autoupdatingCurrent)
  }

  static func date(fromKey key: String, in timeZone: TimeZone) -> Date? {
    guard let noon = noon(of: key, format: "yyyy-MM-dd", timeZone: timeZone) else { return nil }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    return calendar.startOfDay(for: noon)
  }

  static func normalizedDateKey(from raw: String) -> String? {
    normalizedDateKey(from: raw, in: .autoupdatingCurrent)
  }

  static func normalizedDateKey(from raw: String, in timeZone: TimeZone) -> String? {
    let canonicalFormatter = makeDateFormatter(
      format: "yyyy-MM-dd",
      timeZone: timeZone)
    if let date = noon(of: raw, format: "yyyy-MM-dd", timeZone: timeZone) {
      return canonicalFormatter.string(from: date)
    }

    let formats = [
      "MMM d, yyyy",
      "MMMM d, yyyy",
      "d MMM yyyy",
      "d MMMM yyyy",
      "yyyy/MM/dd",
      "yyyy.MM.dd",
    ]
    for format in formats {
      if let date = noon(of: raw, format: format, timeZone: timeZone) {
        return canonicalFormatter.string(from: date)
      }
    }

    return nil
  }

  static func startOfToday() -> Date {
    Calendar.autoupdatingCurrent.startOfDay(for: Date())
  }

  static func dateKeyDaysAgo(_ days: Int) -> String {
    let calendar = Calendar.autoupdatingCurrent
    let base = calendar.startOfDay(for: Date())
    let target = calendar.date(byAdding: .day, value: -days, to: base) ?? base
    return dateKey(for: target)
  }

  // Some time zones skip midnight when daylight saving starts, so a date alone, which
  // means midnight, can fail to parse.
  private static func noon(of raw: String, format: String, timeZone: TimeZone) -> Date? {
    makeDateFormatter(format: format + " HH", timeZone: timeZone).date(from: raw + " 12")
  }

  private static func makeDateFormatter(
    format: String,
    timeZone: TimeZone
  ) -> DateFormatter {
    let identifier = timeZone.identifier
    let key = "\(identifier)|\(format)" as NSString
    if let formatter = dateFormatters.object(forKey: key) {
      return formatter
    }

    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    // Cached formatters must keep their timezone when the system timezone changes.
    formatter.timeZone = TimeZone(identifier: identifier) ?? timeZone
    formatter.dateFormat = format
    formatter.isLenient = false
    dateFormatters.setObject(formatter, forKey: key)
    return formatter
  }
}

/// Converts each distinct date once. A year of stored usage has thousands of rows but only a few
/// hundred dates, and parsing one is slow.
struct DateKeyCache {
  let timeZone: TimeZone
  private var normalizedKeys: [String: String?] = [:]
  private var dates: [String: Date?] = [:]

  init(timeZone: TimeZone) {
    self.timeZone = timeZone
  }

  mutating func normalizedKey(from raw: String) -> String? {
    if let known = normalizedKeys[raw] { return known }
    let key = DateHelper.normalizedDateKey(from: raw, in: timeZone)
    normalizedKeys[raw] = .some(key)
    return key
  }

  mutating func date(fromKey key: String) -> Date? {
    if let known = dates[key] { return known }
    let date = DateHelper.date(fromKey: key, in: timeZone)
    dates[key] = .some(date)
    return date
  }
}
