import QtQuick
import QtQuick.Controls
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Format.js" as Format

// What the panel shows: the total, a chart with its legend, and the subscription limits.
PanelKeyCatcher {
  id: root

  required property var service

  readonly property var locale: Qt.locale(Commons.I18n.formatLocale)
  readonly property var report: service && service.hasUsage ? service.report : null
  readonly property string view: service ? service.view : "today"
  readonly property string group: service ? service.group : "agent"
  readonly property var chart: report ? report.views[group][view] : null
  readonly property var limitSources: service
    ? service.limitSources.filter(function(source) { return source.active }) : []

  readonly property color foreground: Commons.Color.popups.text
  readonly property color dim: Util.alpha(foreground, 0.65)

  readonly property var viewNames: ["today", "week", "month", "year"]
  readonly property var groupNames: ["agent", "model", "machine"]

  function step(names, name, by) {
    return names[(names.indexOf(name) + by + names.length) % names.length]
  }

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  implicitHeight: column.implicitHeight

  onMoveRequested: function(dx, dy) {
    if (dx !== 0 && root.service) root.service.setView(root.step(root.viewNames, root.view, dx))
    if (dy !== 0)
      flick.contentY = Math.max(0, Math.min(flick.contentHeight - flick.height, flick.contentY + dy * Style.space(40)))
  }
  onTextKey: function(text) {
    if (!root.service) return
    if (text === "g") root.service.group = root.step(root.groupNames, root.group, 1)
    if (text === "r") root.service.refresh(true)
  }

  // Everything scrolls together on a screen too short for it.
  Flickable {
    id: flick
    anchors.fill: parent
    contentWidth: width
    contentHeight: column.implicitHeight
    clip: true
    interactive: contentHeight > height
    boundsBehavior: Flickable.StopAtBounds
    WheelScroll { flickable: flick }

    Column {
      id: column
      width: parent.width
      spacing: Style.space(12)

      PanelHero {
        id: hero
        width: parent.width
        title: root.chart ? Format.money(root.chart.total, 2, root.locale) : "VibePulse"
        meta: {
          var refreshing = !!root.service && root.service.refreshing
          if (!root.report) return refreshing ? strings.t("loading") : ""
          // Until the year has been read, its total covers only part of it.
          var partial = root.view === "year" && !root.report.yearReady
          if (partial && refreshing) return strings.t("year.loading")
          // There is no time until every agent has been read once.
          if (!root.report.updatedAt) return partial ? strings.t("year.notLoaded") : refreshing ? strings.t("loading") : ""
          var at = new Date(root.report.updatedAt * 1000)
          var today = at.toDateString() === new Date().toDateString()
          var updated = strings.t("updated").arg(root.locale.toString(at, today ? "HH:mm" : "MMM d, HH:mm"))
          return partial ? strings.t("year.notLoaded") + " · " + updated : updated
        }
        foreground: root.foreground
        iconComponent: Component {
          PlainText {
            text: "󰐰"
            font.pixelSize: Style.font.display
          }
        }
        trailingControl: Component {
          PanelActionButton {
            iconText: "󰑐"
            tooltipText: strings.t("refresh")
            foreground: root.foreground
            enabled: !!root.service && !root.service.refreshing
            onClicked: root.service.refresh(true)
          }
        }
      }

      Column {
        spacing: Style.space(6)

        ButtonGroup {
          focusable: false
          foreground: root.foreground
          fontSize: Style.font.bodySmall
          value: root.view
          options: root.viewNames.map(function(name) { return { value: name, label: strings.t("view." + name) } })
          onChanged: function(name) { root.service.setView(name) }
        }

        ButtonGroup {
          focusable: false
          foreground: root.foreground
          fontSize: Style.font.bodySmall
          value: root.group
          options: root.groupNames.map(function(name) { return { value: name, label: strings.t("group." + name) } })
          onChanged: function(name) { root.service.group = name }
        }
      }

      Column {
        width: parent.width
        spacing: Style.space(4)
        // The tooltip hangs below the chart, over the legend.
        z: 1

        PlainText {
          text: strings.t(root.view === "month" ? "chart.byDay" : root.view === "year" ? "chart.byMonth" : "chart.cumulative")
          color: root.dim
          font.pixelSize: Style.font.caption
        }

        UsageChart {
          id: chartView
          width: parent.width
          chart: root.chart
          view: root.view
          strings: strings
          dim: root.dim
          tooltipBottom: flick.contentY + flick.height - parent.y - y
        }
      }

      Flickable {
        id: legend
        readonly property var items: (root.chart ? root.chart.series.slice() : []).sort(function(a, b) {
          return b.total - a.total || a.name.localeCompare(b.name)
        })
        readonly property int maximumRows: root.limitSources.length > 0 ? 4 : 8
        readonly property int rowHeight: Style.space(18)
        visible: items.length > 0
        width: parent.width
        height: Math.min(Math.ceil(items.length / 2), maximumRows) * rowHeight
        contentHeight: grid.height
        clip: true
        interactive: contentHeight > height
        boundsBehavior: Flickable.StopAtBounds
        ScrollBar.vertical: ScrollBar { policy: legend.interactive ? ScrollBar.AlwaysOn : ScrollBar.AlwaysOff }
        WheelScroll { flickable: legend; stepHeight: legend.rowHeight; enabled: legend.interactive }

        Grid {
          id: grid
          columns: 2
          columnSpacing: Style.space(16)
          Repeater {
            model: legend.items

            CostRow {
              required property var modelData
              width: (legend.width - grid.columnSpacing - (legend.interactive ? Style.space(10) : 0)) / 2
              height: legend.rowHeight
              swatch: modelData.color
              name: modelData.name
              cost: Format.money(modelData.total, 2, root.locale)
            }
          }
        }
      }

      PlainText {
        visible: text !== ""
        width: parent.width
        text: root.service ? root.service.error : ""
        wrapMode: Text.Wrap
        maximumLineCount: 4
        elide: Text.ElideRight
      }

      PanelSeparator {
        visible: root.limitSources.length > 0
        foreground: root.foreground
      }

      LimitsSection {
        visible: root.limitSources.length > 0
        width: parent.width
        sources: root.limitSources
        strings: strings
        dim: root.dim
      }
    }
  }
}
