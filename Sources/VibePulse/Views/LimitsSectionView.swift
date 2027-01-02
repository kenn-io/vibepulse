import SwiftUI

/// What is left of each subscription, and whether it will last until it resets.
struct LimitsSectionView: View {
  @ObservedObject var limits: LimitsModel
  /// The limits scroll when they do not fit in this.
  let maximumHeight: CGFloat
  @State private var contentHeight: CGFloat = 0

  var body: some View {
    if !limits.enabledProviders.isEmpty {
      Divider()
      ScrollView(.vertical) {
        content
          .padding(.trailing, isScrolling ? 6 : 0)
          .background(
            GeometryReader { geometry in
              Color.clear.preference(key: LimitsHeightKey.self, value: geometry.size.height)
            }
          )
      }
      .onPreferenceChange(LimitsHeightKey.self) { contentHeight = $0 }
      .scrollIndicators(isScrolling ? .visible : .hidden)
      .frame(height: min(contentHeight, maximumHeight))
    }
  }

  private var isScrolling: Bool { contentHeight > maximumHeight }

  private var content: some View {
    // Redraws keep the countdowns moving while the menu is open.
    TimelineView(.everyMinute) { _ in
      let now = Date()
      let providers = LimitProvider.allCases.filter(limits.enabledProviders.contains)
      // One grid for all providers, so their bars line up.
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
        Text("This Mac")
          .font(.caption)
          .foregroundColor(.secondary)
        ForEach(providers) { provider in
          header(provider, now: now)
            .padding(.top, provider == providers.first ? 0 : 6)
          if limits.isBilledByUse(provider) {
            GridRow {
              Text("Vertex AI")
              Text("Billed by use")
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
          }
          if let reading = limits.readings[provider] {
            ForEach(Array(reading.windows.enumerated()), id: \.offset) { _, window in
              LimitRow(window: window, asOf: reading.asOf, now: now)
            }
          }
          if let error = limits.errors[provider] {
            Text(error)
              .font(.caption)
              .foregroundColor(.red)
              .lineLimit(3)
              .fixedSize(horizontal: false, vertical: true)
              .help(error)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func header(_ provider: LimitProvider, now: Date) -> some View {
    let reading = limits.readings[provider]
    return HStack(alignment: .firstTextBaseline) {
      Text(provider.displayName)
        .font(.subheadline.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      Spacer()
      if let reading, let age = LimitText.age(reading.asOf, now: now) {
        Text(age)
          .font(.caption)
          .foregroundColor(.secondary)
      } else if reading == nil, limits.errors[provider] == nil, !limits.isBilledByUse(provider) {
        ProgressView()
          .controlSize(.mini)
          .accessibilityLabel("Loading")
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

    GridRow {
      Text(window.name)
        .lineLimit(1)
      if forecast == .resetPassed {
        Text("Reset since the last reading")
          .foregroundColor(.secondary)
      } else {
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 8) {
            LimitBar(
              leftFraction: window.leftPercent / 100,
              evenPaceFraction: window.evenPaceLeftPercent(asOf: asOf).map { $0 / 100 },
              color: color(forecast))
            Text(LimitText.left(window.leftPercent))
              .monospacedDigit()
              .frame(width: 56, alignment: .trailing)
          }
          if let detail = LimitText.detail(forecast, resetsAt: window.resetsAt, now: now) {
            detail
              .font(.caption)
              .monospacedDigit()
              .fixedSize()
          }
        }
      }
    }
    .font(.subheadline)
    .help(LimitText.help(window, asOf: asOf, now: now))
    .accessibilityElement(children: .combine)
  }

  private func color(_ forecast: LimitForecast?) -> Color {
    switch forecast {
    case .usedUp: return .red
    case .runsOut: return .orange
    default: return .accentColor
    }
  }
}

/// How much is left, with a mark where an even pace would be. A bar that ends short of the mark
/// is being used too fast.
private struct LimitBar: View {
  let leftFraction: Double
  let evenPaceFraction: Double?
  let color: Color

  private static let height: CGFloat = 6
  private static let markWidth: CGFloat = 2

  var body: some View {
    GeometryReader { geometry in
      let width = geometry.size.width
      ZStack(alignment: .leading) {
        // An empty bar would make a used-up limit the quietest one.
        Capsule().fill(leftFraction > 0 ? Color.primary.opacity(0.12) : color.opacity(0.35))
          .frame(height: Self.height)
        if leftFraction > 0 {
          Capsule().fill(color)
            .frame(width: max(width * leftFraction, Self.height), height: Self.height)
        }
        if let evenPaceFraction, leftFraction > 0 {
          Capsule().fill(Color.primary)
            .frame(width: Self.markWidth, height: geometry.size.height)
            .offset(x: (width - Self.markWidth) * evenPaceFraction)
        }
      }
      .frame(maxHeight: .infinity)
    }
    .frame(height: Self.height + 4)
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

  /// The estimate stands out when the limit will not last. The color of the bar only repeats it.
  static func detail(_ forecast: LimitForecast?, resetsAt: Date?, now: Date) -> Text? {
    let reset = resetsAt.map { countdown(to: $0, now: now) }
    func quiet(_ text: String) -> Text { Text(text).foregroundColor(.secondary) }
    switch forecast {
    case .usedUp:
      return Text("Used up") + quiet(reset.map { " · resets in \($0)" } ?? "")
    case .runsOut(let date):
      return Text("Runs out in \(countdown(to: date, now: now))")
        + quiet(reset.map { " · resets in \($0)" } ?? "")
    case .lastsUntilReset:
      return quiet("Lasts until reset in \(reset ?? "")")
    case .resetPassed:
      return nil
    case nil:
      return reset.map { quiet("Resets in \($0)") }
    }
  }

  static func help(_ window: LimitWindow, asOf: Date, now: Date) -> String {
    [
      window.resetsAt.map { "Resets \(exactTime($0, now: now))." },
      window.evenPaceLeftPercent(asOf: asOf).map {
        "At an even pace, \(left($0)) (the mark on the bar)."
      },
    ].compactMap { $0 }.joined(separator: " ")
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
