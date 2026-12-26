import QtQuick
import QtQuick.Shapes
import qs.Commons
import qs.Commons as Commons
import "Format.js" as Format

// Spend over time: lines for today and the last 7 days, stacked bars for 30 days and the year.
Item {
  id: root

  required property var chart
  required property string view
  required property var strings
  required property color dim
  // How far down the tooltip may reach, in this item's coordinates.
  required property real tooltipBottom

  readonly property real startTime: chart ? chart.start : 0
  readonly property real endTime: chart ? chart.end : 1
  readonly property var times: chart ? chart.times : []
  readonly property var series: chart ? chart.series : []
  readonly property bool isLine: !!chart && chart.kind === "line"
  readonly property bool isEmpty: series.length === 0 || times.length === 0
  readonly property var locale: Qt.locale(Commons.I18n.formatLocale)

  readonly property var ticks: {
    var highest = 0
    for (var i = 0; i < times.length; i++) {
      var stacked = 0
      for (var s = 0; s < series.length; s++) {
        stacked = isLine ? Math.max(stacked, series[s].values[i]) : stacked + series[s].values[i]
      }
      highest = Math.max(highest, stacked)
    }
    return Format.axisTicks(highest)
  }
  readonly property real ceiling: ticks[ticks.length - 1]

  property int hovered: -1
  onChartChanged: hovered = -1

  implicitHeight: Style.space(160)

  function dateAt(index) { return new Date(times[index] * 1000) }
  function xOf(time) { return (time - startTime) / (endTime - startTime) * plot.width }
  function yOf(cost) { return plot.height * (1 - cost / ceiling) }
  function tickText(cost) {
    var step = ticks[1]
    return Format.money(cost, step < 1 ? 2 : step % 1 ? 1 : 0, root.locale)
  }
  // Today's samples have a moment. The other views have a slot for each day or month.
  function centerOf(index) {
    if (view === "today") return xOf(times[index])
    return (xOf(times[index]) + xOf(index + 1 < times.length ? times[index + 1] : endTime)) / 2
  }

  readonly property var xLabels: {
    var labels = []
    if (!chart) return labels
    if (view === "today") {
      for (var hour = 0; hour < 24; hour += 4) {
        var at = new Date(startTime * 1000)
        at.setHours(hour)
        labels.push({ x: xOf(at.getTime() / 1000), text: locale.toString(at, "HH:mm") })
      }
      return labels
    }
    var stride = ({ week: 1, month: 5, year: 2 })[view]
    var format = ({ week: "ddd", month: "MMM d", year: "MMM" })[view]
    for (var i = 0; i < times.length; i += stride)
      labels.push({ x: centerOf(i), text: locale.toString(dateAt(i), format) })
    return labels
  }

  PlainText {
    anchors.centerIn: parent
    visible: !!root.chart && root.isEmpty
    text: root.strings.t("chart.noUsage")
    color: root.dim
  }

  Item {
    id: plot
    visible: !root.isEmpty
    anchors.fill: parent
    anchors.leftMargin: Math.ceil(yAxis.width) + Style.space(8)
    anchors.topMargin: Style.space(6)
    anchors.bottomMargin: Style.space(18)

    Repeater {
      model: root.ticks

      Rectangle {
        required property real modelData
        width: plot.width
        height: 1
        y: Math.round(root.yOf(modelData))
        color: Util.alpha(Commons.Color.popups.text, 0.12)
      }
    }

    Repeater {
      model: root.xLabels

      PlainText {
        required property var modelData
        x: Math.max(0, Math.min(modelData.x - width / 2, plot.width - width))
        y: plot.height + Style.space(4)
        text: modelData.text
        color: root.dim
        font.pixelSize: Style.font.caption
      }
    }

    Repeater {
      model: root.isLine ? [] : root.times.length

      Item {
        id: column
        required property int index
        readonly property real slot: root.centerOf(index) * 2 - root.xOf(root.times[index]) * 2
        width: Math.max(2, Math.min(Style.space(24), Math.round(slot * 0.75)))
        x: Math.round(root.centerOf(index) - width / 2)
        height: plot.height

        readonly property var parts: {
          var parts = []
          var below = 0
          for (var s = 0; s < root.series.length; s++) {
            var cost = root.series[s].values[index]
            if (cost <= 0) continue
            parts.push({ from: below, to: below + cost, color: root.series[s].color })
            below += cost
          }
          return parts
        }

        Repeater {
          model: column.parts

          Rectangle {
            required property var modelData
            readonly property real base: Math.round(root.yOf(modelData.from))
            y: Math.round(root.yOf(modelData.to))
            width: column.width
            height: Math.max(1, base - y)
            color: modelData.color
          }
        }
      }
    }

    Rectangle {
      visible: root.hovered >= 0
      width: 1
      height: plot.height
      x: root.hovered >= 0 ? Math.round(root.centerOf(root.hovered)) : 0
      color: Util.alpha(Commons.Color.popups.text, 0.4)
    }

    Repeater {
      model: root.isLine ? root.series : []

      Item {
        id: line
        required property var modelData
        readonly property var points: modelData.values.map(function(cost, i) {
          return Qt.point(root.centerOf(i), root.yOf(cost))
        })
        anchors.fill: parent

        Shape {
          anchors.fill: parent
          preferredRendererType: Shape.CurveRenderer
          ShapePath {
            strokeColor: line.modelData.color
            strokeWidth: 2
            fillColor: "transparent"
            capStyle: ShapePath.RoundCap
            joinStyle: ShapePath.RoundJoin
            PathPolyline { path: line.points }
          }
        }

        // Where the line is now, or where the pointer is. One sample alone has no line to see.
        Rectangle {
          readonly property var at: line.points[root.hovered >= 0 ? root.hovered : line.points.length - 1]
          visible: !!at
          width: 8
          height: 8
          radius: 4
          x: at ? at.x - 4 : 0
          y: at ? at.y - 4 : 0
          color: line.modelData.color
        }
      }
    }

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.NoButton
      onExited: root.hovered = -1
      onPositionChanged: function(mouse) {
        var time = root.startTime + mouse.x / width * (root.endTime - root.startTime)
        root.hovered = root.view === "today" ? Format.nearest(root.times, time)
          : Format.slotAt(root.times, root.endTime, time)
      }
    }
  }

  Repeater {
    model: root.isEmpty ? [] : root.ticks

    PlainText {
      required property real modelData
      x: Math.ceil(yAxis.width) - width
      y: plot.y + root.yOf(modelData) - height / 2
      text: root.tickText(modelData)
      color: root.dim
      font.pixelSize: Style.font.caption
    }
  }

  // As wide as the longest amount on the axis.
  TextMetrics {
    id: yAxis
    font.family: Style.font.family
    font.pixelSize: Style.font.caption
    text: root.tickText(root.ceiling)
  }

  Rectangle {
    id: tooltip

    readonly property var rows: {
      if (root.hovered < 0) return []
      return root.series.map(function(item) {
        return { name: item.name, color: item.color, cost: item.values[root.hovered] }
      }).filter(function(row) { return row.cost > 0.0001 })
        .sort(function(a, b) { return b.cost - a.cost || a.name.localeCompare(b.name) })
    }
    readonly property int rowHeight: Style.space(17)
    readonly property int room: Math.max(2, Math.floor((root.tooltipBottom - y - Style.space(16)) / rowHeight) - 1)
    readonly property int shown: rows.length > room ? room - 1 : rows.length

    visible: rows.length > 0
    z: 1
    width: Math.min(Style.space(260), root.width)
    height: content.height + Style.space(16)
    x: root.hovered < 0 ? 0
      : Math.max(0, Math.min(plot.x + root.centerOf(root.hovered) - width / 2, root.width - width))
    y: root.height + Style.space(2)
    // Opaque even where the theme's tooltips are not, because it covers the legend.
    color: Util.alpha(Commons.Color.tooltip.background, 1)
    border.color: Commons.Color.tooltip.border
    border.width: Style.normalBorderWidth
    radius: Style.cornerRadius

    Column {
      id: content
      x: Style.space(8)
      y: Style.space(8)
      width: parent.width - Style.space(16)

      PlainText {
        height: tooltip.rowHeight
        color: root.dim
        text: {
          if (root.hovered < 0) return ""
          var format = ({ today: "HH:mm", week: "MMM d", month: "MMM d", year: "MMMM yyyy" })[root.view]
          var when = root.locale.toString(root.dateAt(root.hovered), format)
          return root.view === "week" ? root.strings.t("chart.through").arg(when) : when
        }
      }

      Repeater {
        model: tooltip.rows.slice(0, tooltip.shown)

        CostRow {
          required property var modelData
          width: content.width
          height: tooltip.rowHeight
          swatch: modelData.color
          name: modelData.name
          cost: Format.money(modelData.cost, 2, root.locale)
        }
      }

      CostRow {
        readonly property var hidden: tooltip.rows.slice(tooltip.shown)
        visible: hidden.length > 0
        width: content.width
        height: tooltip.rowHeight
        name: root.strings.tn("chart.more", hidden.length).arg(Commons.I18n.formatNumber(hidden.length))
        cost: Format.money(hidden.reduce(function(sum, row) { return sum + row.cost }, 0), 2, root.locale)
      }
    }
  }
}
