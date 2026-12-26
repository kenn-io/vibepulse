import QtQuick
import qs.Commons
import qs.Commons as Commons

// What is left of each subscription.
Column {
  id: root

  required property var sources
  required property var strings
  required property color dim

  property real now: Date.now() / 1000

  spacing: Style.space(12)

  // Keeps the countdowns moving while the panel is open.
  Timer {
    interval: 30000
    repeat: true
    triggeredOnStart: true
    running: root.visible
    onTriggered: root.now = Date.now() / 1000
  }

  // One width for all names, so that the bars line up.
  readonly property real nameWidth: {
    var widest = 0
    for (var i = 0; i < sources.length; i++) {
      var limits = sources[i].reading ? sources[i].reading.windows : []
      for (var j = 0; j < limits.length; j++) widest = Math.max(widest, metrics.advanceWidth(limits[j].name))
    }
    return Math.min(Math.ceil(widest), root.width * 0.4)
  }

  FontMetrics {
    id: metrics
    font.family: Style.font.family
    font.pixelSize: Style.font.bodySmall
  }

  Repeater {
    model: root.sources

    Column {
      id: provider
      required property var modelData
      readonly property var reading: modelData.reading
      width: root.width
      spacing: Style.space(5)

      Item {
        width: parent.width
        height: title.implicitHeight

        PlainText {
          id: title
          anchors.left: parent.left
          text: provider.modelData.name
          font.bold: true
        }

        PlainText {
          anchors.right: parent.right
          color: root.dim
          font.pixelSize: Style.font.caption
          text: {
            if (!provider.reading) return provider.modelData.error === "" ? root.strings.t("loading") : ""
            // The age of a recent reading does not matter.
            if (root.now - provider.reading.asOf <= 600) return ""
            var at = new Date(provider.reading.asOf * 1000)
            var today = at.toDateString() === new Date(root.now * 1000).toDateString()
            return root.strings.t("limit.asOf").arg(Qt.locale(Commons.I18n.formatLocale).toString(at, today ? "HH:mm" : "MMM d, HH:mm"))
          }
        }
      }

      Repeater {
        model: provider.reading ? provider.reading.windows : []

        LimitRow {
          required property var modelData
          width: provider.width
          limit: modelData
          now: root.now
          nameWidth: root.nameWidth
          strings: root.strings
          dim: root.dim
        }
      }

      PlainText {
        visible: text !== ""
        width: parent.width
        text: provider.modelData.error
        font.pixelSize: Style.font.caption
        wrapMode: Text.Wrap
        maximumLineCount: 3
        elide: Text.ElideRight
      }
    }
  }
}
