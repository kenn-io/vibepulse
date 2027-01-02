import AppKit
import SwiftUI

struct MenuContentView: View {
  @EnvironmentObject private var model: AppModel
  @EnvironmentObject private var updaterController: UpdaterController
  private var chartMode: ChartMode { model.chartMode }
  @State private var aggregationMode: UsageAggregationMode = .agent
  @State private var menuHeight: CGFloat?
  @State private var surroundingHeight: CGFloat = 0

  private let legendRowHeight: CGFloat = 28
  private let legendRowSpacing: CGFloat = 8

  var body: some View {
    let palette = seriesPalette

    return VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 12) {
        header
        totalSection
        if let warning = model.databaseWarning {
          Text(warning)
            .font(.caption)
            .foregroundColor(.red)
        }
        selectorControls

        Text(chartCaption)
          .font(.caption)
          .foregroundColor(.secondary)

        UsageChartView(
          mode: chartMode,
          dateContext: model.chartDateContext,
          cumulativeSeries: visibleCumulativeSeries,
          historySeries: visibleDailySeries,
          palette: palette,
          machineLabels: model.machineLabels,
          emptyMessage: chartMode == .today ? emptyTodayMessage : emptyHistoryMessage,
          tooltipBottomLimit: menuHeight.map { $0 - 8 }
        )
        // The hover tooltip hangs below the chart, over the legend.
        .zIndex(1)

        totalsBreakdown(palette: palette)

        if let status = model.statusMessage {
          Text(status)
            .font(.caption)
            .foregroundColor(.red)
            .lineLimit(4)
            // Without this, the menu window sizes the text to one line.
            .fixedSize(horizontal: false, vertical: true)
            .help(status)
        }
      }
      .background(SurroundingHeightReader())
      // The chart tooltip can reach past the legend.
      .zIndex(1)

      LimitsSectionView(limits: model.limits, maximumHeight: heightLeftForLimits)

      VStack(alignment: .leading, spacing: 12) {
        Divider()

        if let update = updaterController.pendingUpdate {
          updateRow(update)
        }

        controls
      }
      .background(SurroundingHeightReader())
    }
    .padding(12)
    .background(
      GeometryReader { geo in
        Color.clear.preference(key: MenuHeightKey.self, value: geo.size.height)
      }
    )
    .onPreferenceChange(MenuHeightKey.self) { menuHeight = $0 }
    .onPreferenceChange(SurroundingHeightKey.self) { surroundingHeight = $0 }
    .coordinateSpace(name: UsageChartView.menuCoordinateSpace)
    .frame(width: 360)
    .background(Color(nsColor: .windowBackgroundColor))
    .background(MenuWindowObserver { model.refreshNow(refreshHistory: false) })
  }

  /// The buttons at the bottom must stay on the screen, whatever else the menu is showing.
  private var heightLeftForLimits: CGFloat {
    // Padding, the divider and the gaps around the limits, and the gap below the menu bar.
    let spacing: CGFloat = 80
    let screen = NSScreen.main?.visibleFrame.height ?? 900
    return max(screen - surroundingHeight - spacing, 0)
  }

  private var selectorControls: some View {
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
      GridRow {
        selectorLabel("View")
        Picker("View", selection: $model.chartMode) {
          ForEach(ChartMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
      }

      GridRow {
        selectorLabel("Group")
        Picker("Group", selection: $aggregationMode) {
          ForEach(UsageAggregationMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
      }
    }
  }

  private func selectorLabel(_ title: String) -> some View {
    Text(title)
      .font(.headline)
      .gridColumnAlignment(.leading)
  }

  private var header: some View {
    HStack(spacing: 8) {
      Image(systemName: "waveform.path.ecg")
        .font(.title3)
        .foregroundColor(.accentColor)
      Text("VibePulse")
        .font(.headline)
      Spacer()
      statusIndicator
    }
  }

  private var statusIndicator: some View {
    ZStack(alignment: .trailing) {
      if let lastUpdated = model.lastUpdated {
        Text(lastUpdated, format: .dateTime.hour().minute())
          .font(.caption)
          .foregroundColor(.secondary)
          .opacity(model.isRefreshing ? 0 : 1)
          .monospacedDigit()
      } else {
        Text(" ")
          .font(.caption)
          .foregroundColor(.secondary)
          .opacity(0)
      }

      if model.isRefreshing {
        ProgressView()
          .scaleEffect(0.7)
      }
    }
    .frame(width: 70, height: 16, alignment: .trailing)
    .animation(.none, value: model.isRefreshing)
  }

  private var totalSection: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(combinedTotalText)
        .font(.system(size: 28, weight: .semibold, design: .rounded))
        .monospacedDigit()
      Text(combinedTotalSubtitle)
        .font(.caption)
        .foregroundColor(.secondary)
    }
  }

  private func totalsBreakdown(palette: UsageSeriesPalette) -> some View {
    ScrollView(.vertical) {
      totalsGrid(palette: palette)
    }
    .scrollIndicators(
      toolBreakdown.count > maximumLegendItems ? .visible : .hidden
    )
    .frame(height: legendHeight)
  }

  private func totalsGrid(palette: UsageSeriesPalette) -> some View {
    LazyVGrid(columns: legendColumns, alignment: .leading, spacing: legendRowSpacing) {
      ForEach(toolBreakdown) { total in
        ToolTotalLegendItem(
          total: total,
          color: palette.color(for: total.series),
          machineLabels: model.machineLabels
        )
        .frame(height: legendRowHeight, alignment: .topLeading)
      }
    }
  }

  private var legendHeight: CGFloat {
    let rows = UsageLegendLayout.visibleRowCount(
      for: toolBreakdown.count, maximumItems: maximumLegendItems)
    guard rows > 0 else { return 0 }
    return CGFloat(rows) * legendRowHeight + CGFloat(rows - 1) * legendRowSpacing
  }

  // Limits are turned on in Settings, while the menu is closed. Opening it redraws this view.
  private var maximumLegendItems: Int {
    UsageLegendLayout.maximumVisibleItems(
      showingLimits: !model.limits.enabledProviders.isEmpty)
  }

  private var legendColumns: [GridItem] {
    [
      GridItem(.flexible(minimum: 120), alignment: .leading),
      GridItem(.flexible(minimum: 120), alignment: .leading),
    ]
  }

  private func updateRow(_ update: PendingUpdate) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "arrow.down.circle.fill")
        .foregroundColor(.accentColor)
      Text(update.version.isEmpty ? "Update" : "Version \(update.version)")
        .font(.callout)
      Spacer()
      Button(update.actionTitle) {
        updaterController.installPendingUpdate()
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
    }
  }

  private var isUpdateReadyToInstall: Bool {
    if case .readyToInstall = updaterController.pendingUpdate { return true }
    return false
  }

  private var controls: some View {
    HStack {
      Button("Refresh") {
        model.refreshNow()
      }
      .disabled(model.isRefreshing)

      Button("Settings") {
        model.openSettings()
      }

      // Sparkle runs no new checks while a downloaded update waits for a restart.
      if !isUpdateReadyToInstall {
        Button("Check for Updates\u{2026}") {
          updaterController.checkForUpdates()
        }
        .disabled(!updaterController.isAvailable)
      }

      Spacer()

      Button("Quit") {
        NSApp.terminate(nil)
      }
    }
    .buttonStyle(.borderless)
    .font(.caption)
  }

  private var chartCaption: String {
    switch chartMode {
    case .today, .sevenDays:
      return "Cumulative"
    case .thirtyDays:
      return "By Day"
    case .oneYear:
      return "By Month"
    }
  }

  private var combinedTotalText: String {
    switch chartMode {
    case .today:
      let total = selectedTotals.reduce(0) { $0 + $1.totalCost }
      return Formatters.currencyString(total)
    case .sevenDays, .thirtyDays, .oneYear:
      let total = visibleDailySeries.reduce(0) { $0 + $1.cost }
      return Formatters.currencyString(total)
    }
  }

  private var combinedTotalSubtitle: String {
    switch chartMode {
    case .today:
      return "Combined today by \(aggregationMode.title.lowercased()) via agentsview"
    case .sevenDays:
      return "Combined (last 7 days) by \(aggregationMode.title.lowercased())"
    case .thirtyDays:
      return "Combined (last 30 days) by \(aggregationMode.title.lowercased())"
    case .oneYear:
      guard model.isYearLoaded else {
        return model.isRefreshing ? "Loading full year" : "Full year not loaded"
      }
      return "Combined (last 12 months) by \(aggregationMode.title.lowercased())"
    }
  }

  private var toolBreakdown: [ToolTotal] {
    let totals: [ToolTotal]
    switch chartMode {
    case .today:
      totals = selectedTotals.filter { $0.totalCost > 0.0001 }
    case .sevenDays, .thirtyDays, .oneYear:
      var totalsBySeries: [UsageSeriesKey: Double] = [:]
      for point in visibleDailySeries {
        totalsBySeries[point.series, default: 0] += point.cost
      }
      totals = totalsBySeries.compactMap { series, total in
        guard total > 0.0001 else { return nil }
        return ToolTotal(series: series, totalCost: total)
      }
    }
    return UsageLegendLayout.sortedTotals(totals)
  }

  private var selectedCumulativeSeries: [UsageSeriesPoint] {
    switch aggregationMode {
    case .agent:
      return model.cumulativeSeries
    case .model:
      return model.modelCumulativeSeries
    case .machine:
      return model.machineCumulativeSeries
    }
  }

  private var selectedDailySeries: [UsageSeriesPoint] {
    switch aggregationMode {
    case .agent:
      return model.dailySeries
    case .model:
      return model.modelDailySeries
    case .machine:
      return model.machineDailySeries
    }
  }

  private var selectedTotals: [ToolTotal] {
    switch aggregationMode {
    case .agent:
      return model.toolTotals
    case .model:
      return model.modelTotals
    case .machine:
      return model.machineTotals
    }
  }

  private var seriesPalette: UsageSeriesPalette {
    UsageSeriesPalette(
      series: UsageSeriesPalette.canonicalSeries(
        thirtyDaySeries: selectedDailySeries,
        todayCumulativeSeries: visibleCumulativeSeries,
        todayTotals: selectedTotals))
  }

  private var emptyTodayMessage: String {
    // Older agentsview versions report totals without a breakdown.
    if !UsageSeriesFilters.visibleCumulativeSeries(model.cumulativeSeries).isEmpty {
      return "Today's usage has no breakdown by \(aggregationMode.title.lowercased())."
    }
    guard let lastUpdated = model.lastUpdated, lastUpdated >= model.chartDateContext.startOfToday
    else { return "Today's usage has not loaded yet." }
    return "No usage yet today."
  }

  private var emptyHistoryMessage: String {
    UsageSeriesFilters.visibleDailySeries(model.dailySeries, mode: chartMode).isEmpty
      ? "No usage in this period."
      : "Usage in this period has no breakdown by \(aggregationMode.title.lowercased())."
  }

  private var visibleCumulativeSeries: [UsageSeriesPoint] {
    UsageSeriesFilters.visibleCumulativeSeries(selectedCumulativeSeries)
  }

  private var visibleDailySeries: [UsageSeriesPoint] {
    if chartMode == .oneYear {
      let points: [UsageSeriesPoint]
      switch aggregationMode {
      case .agent: points = model.monthlySeries
      case .model: points = model.modelMonthlySeries
      case .machine: points = model.machineMonthlySeries
      }
      return points.filter { $0.cost > UsageSeriesFilters.minimumVisibleCost }
    }
    return UsageSeriesFilters.visibleDailySeries(selectedDailySeries, mode: chartMode)
  }
}

private struct MenuHeightKey: PreferenceKey {
  static let defaultValue: CGFloat? = nil
  static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
    value = nextValue() ?? value
  }
}

/// The height of everything above and below the limits.
private struct SurroundingHeightKey: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value += nextValue()
  }
}

private struct SurroundingHeightReader: View {
  var body: some View {
    GeometryReader { geometry in
      Color.clear.preference(key: SurroundingHeightKey.self, value: geometry.size.height)
    }
  }
}

private struct ToolTotalLegendItem: View {
  let total: ToolTotal
  let color: Color
  let machineLabels: [String: String]

  var body: some View {
    HStack(alignment: .top, spacing: 6) {
      Circle()
        .fill(color)
        .frame(width: 8, height: 8)
        .padding(.top, 4)

      VStack(alignment: .leading, spacing: 1) {
        Text(total.series.displayName(machineLabels: machineLabels))
          .lineLimit(1)
          .truncationMode(.middle)
          .minimumScaleFactor(0.85)
        Text(Formatters.currencyString(total.totalCost))
          .monospacedDigit()
      }
      .font(.caption)
      .foregroundColor(.secondary)
    }
  }
}

// MenuBarExtra reuses its window, so SwiftUI onAppear does not run on every open.
private struct MenuWindowObserver: NSViewRepresentable {
  var onOpen: () -> Void

  func makeNSView(context: Context) -> WindowView {
    let view = WindowView()
    view.onOpen = onOpen
    return view
  }

  func updateNSView(_ view: WindowView, context: Context) {
    view.onOpen = onOpen
  }

  final class WindowView: NSView {
    var onOpen: (() -> Void)?
    private var observer: NSObjectProtocol?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let observer { NotificationCenter.default.removeObserver(observer) }
      observer = nil
      guard let window else { return }
      window.styleMask.remove(.resizable)
      observer = NotificationCenter.default.addObserver(
        forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
      ) { [weak self] _ in
        self?.onOpen?()
      }
      if window.isKeyWindow { onOpen?() }
    }

    deinit {
      if let observer { NotificationCenter.default.removeObserver(observer) }
    }
  }
}

extension PendingUpdate {
  fileprivate var actionTitle: String {
    switch self {
    case .available:
      return "Update\u{2026}"
    case .readyToInstall:
      return "Restart to Update"
    }
  }
}
