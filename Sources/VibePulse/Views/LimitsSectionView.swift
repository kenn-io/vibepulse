import AppKit
import SwiftUI

/// What is left of each subscription, and whether it will last until it resets.
struct LimitsSectionView: View {
  // The rest of the menu with a full legend, and room for an update or error message.
  private static let heightOfOtherContent: CGFloat = 600

  @ObservedObject var limits: LimitsModel
  @State private var contentHeight: CGFloat = 0

  var body: some View {
    if !limits.enabledProviders.isEmpty {
      ScrollView(.vertical) {
        content.background(
          GeometryReader { geometry in
            Color.clear.preference(key: LimitsHeightKey.self, value: geometry.size.height)
          }
        )
      }
      .onPreferenceChange(LimitsHeightKey.self) { contentHeight = $0 }
      .scrollIndicators(contentHeight > maximumHeight ? .visible : .hidden)
      .frame(height: min(contentHeight, maximumHeight))
    }
  }

  private var maximumHeight: CGFloat {
    let screen = NSScreen.main?.visibleFrame.height ?? 900
    return min(max(screen - Self.heightOfOtherContent, 100), 300)
  }

  private var content: some View {
    // Redraws keep the countdowns moving while the menu is open.
    TimelineView(.everyMinute) { _ in
      let now = Date()
      VStack(alignment: .leading, spacing: 10) {
        ForEach(LimitProvider.allCases.filter(limits.enabledProviders.contains)) {
          providerLimits($0, now: now)
        }
      }
    }
  }

  private func providerLimits(_ provider: LimitProvider, now: Date) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) {
        Text(provider.displayName)
          .font(.headline)
        Spacer()
        if let reading = limits.readings[provider], let age = LimitText.age(reading.asOf, now: now)
        {
          Text(age)
            .font(.caption)
            .foregroundColor(.secondary)
        }
      }
      if let reading = limits.readings[provider] {
        ForEach(Array(reading.windows.enumerated()), id: \.offset) { _, window in
          LimitRow(window: window, asOf: reading.asOf, now: now)
        }
      } else if limits.errors[provider] == nil {
        Text("Loading…")
          .font(.caption)
          .foregroundColor(.secondary)
      }
      if let error = limits.errors[provider] {
        Text(error)
          .font(.caption)
          .foregroundColor(.red)
          .lineLimit(2)
          .help(error)
      }
    }
  }
}

private struct LimitsHeightKey: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

private struct LimitRow: View {
  let window: LimitWindow
  let asOf: Date
  let now: Date

  var body: some View {
    let forecast = window.forecast(asOf: asOf, now: now)
    let detail = LimitText.detail(forecast, resetsAt: window.resetsAt, now: now)

    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 8) {
        Text(window.name)
          .lineLimit(1)
          .frame(width: 136, alignment: .leading)
        if forecast == .resetPassed {
          Spacer()
        } else {
          LimitBar(fraction: window.leftPercent / 100, color: color(forecast))
          Text(LimitText.left(window.leftPercent))
            .monospacedDigit()
            .frame(width: 58, alignment: .trailing)
        }
      }
      // An untouched limit has nothing to run out of.
      if let detail, window.usedPercent > 0 || forecast == .resetPassed {
        Text(detail)
          .foregroundColor(isWarning(forecast) ? color(forecast) : .secondary)
          .monospacedDigit()
      }
    }
    .font(.caption)
    .help(window.resetsAt.map { "Resets \(LimitText.exactTime($0))" } ?? "")
    .accessibilityElement(children: .combine)
  }

  private func isWarning(_ forecast: LimitForecast?) -> Bool {
    switch forecast {
    case .usedUp, .runsOut: return true
    default: return false
    }
  }

  private func color(_ forecast: LimitForecast?) -> Color {
    switch forecast {
    case .usedUp: return .red
    case .runsOut: return .orange
    default: return .accentColor
    }
  }
}

private struct LimitBar: View {
  let fraction: Double
  let color: Color

  var body: some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule().fill(Color.primary.opacity(0.12))
        if fraction > 0 {
          Capsule().fill(color)
            .frame(width: max(geometry.size.width * fraction, geometry.size.height))
        }
      }
    }
    .frame(height: 6)
    .accessibilityHidden(true)
  }
}

enum LimitText {
  /// Rounded down, so "0% left" and "100% left" are never shown too early.
  static func left(_ percent: Double) -> String {
    if percent > 0, percent < 1 { return "<1% left" }
    // Fractions such as 0.29 are a hair below the whole percent they stand for.
    return "\(Int(percent + 0.000_001))% left"
  }

  static func detail(_ forecast: LimitForecast?, resetsAt: Date?, now: Date) -> String? {
    let reset = resetsAt.map { countdown(to: $0, now: now) }
    switch forecast {
    case .usedUp:
      return ["Used up", reset.map { "resets in \($0)" }].compactMap { $0 }.joined(separator: " · ")
    case .runsOut(let date):
      return "Runs out in \(countdown(to: date, now: now)) · resets in \(reset ?? "")"
    case .lastsUntilReset:
      return "Lasts until reset in \(reset ?? "")"
    case .resetPassed:
      return "Reset since the last reading"
    case nil:
      return reset.map { "Resets in \($0)" }
    }
  }

  static func countdown(to date: Date, now: Date) -> String {
    // Dates come from outside, and converting an absurd one to an integer would crash.
    let minutes = Int(min(max(date.timeIntervalSince(now), 0), .days(999)) / 60)
    let (days, hours) = (minutes / 1440, minutes / 60 % 24)
    if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
    if hours > 0 { return minutes % 60 > 0 ? "\(hours)h \(minutes % 60)m" : "\(hours)h" }
    return minutes > 0 ? "\(minutes)m" : "under 1m"
  }

  /// Nil while a reading is recent enough that its age does not matter.
  static func age(_ asOf: Date, now: Date) -> String? {
    guard now.timeIntervalSince(asOf) > 10 * 60 else { return nil }
    return "as of \(exactTime(asOf, now: now))"
  }

  static func exactTime(_ date: Date, now: Date = Date()) -> String {
    let isToday = Calendar.current.isDate(date, inSameDayAs: now)
    return date.formatted(date: isToday ? .omitted : .abbreviated, time: .shortened)
  }
}
