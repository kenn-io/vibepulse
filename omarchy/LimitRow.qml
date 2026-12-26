import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Format.js" as Format

// One limit: a bar for what is left, and whether it will last until it resets.
Item {
  id: root

  required property var limit
  required property real now
  required property real nameWidth
  required property var strings
  required property color dim

  readonly property string status: Format.limitState(limit, now)
  readonly property bool measured: status !== "resetPassed" && limit.left < 100
  readonly property string reset: limit.resetsAt === null ? "" : Format.countdown(limit.resetsAt - now)

  implicitHeight: measured ? barRow.height + detail.height : name.implicitHeight

  function leftText(percent) {
    var whole = Format.wholePercent(percent)
    return whole < 0 ? strings.t("left.underOne")
      : strings.t("left.percent").arg(Commons.I18n.formatNumber(whole))
  }

  PlainText {
    id: name
    width: root.nameWidth
    anchors.left: parent.left
    text: root.limit.name
    elide: Text.ElideRight
  }

  PlainText {
    anchors.right: parent.right
    visible: !root.measured
    text: root.strings.t(root.status === "resetPassed" ? "limit.resetPassed" : "limit.unused")
    color: root.dim
  }

  Item {
    id: barRow
    visible: root.measured
    anchors.left: name.right
    anchors.leftMargin: Style.space(12)
    anchors.right: parent.right
    height: name.implicitHeight

    // Shows how much is left. A bar that ends short of the mark is being used too fast.
    Item {
      id: bar
      anchors.left: parent.left
      anchors.right: percent.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: parent.verticalCenter
      height: Style.space(10)
      // Not the theme's own warning colors, which some themes make as quiet as their text.
      readonly property color tint: root.status === "usedUp" ? "#dc3c3d"
        : root.status === "runsOut" ? "#f18a59" : Commons.Color.accent

      Rectangle {
        anchors.verticalCenter: parent.verticalCenter
        width: parent.width
        height: Style.space(6)
        radius: height / 2
        // An empty bar would make a used-up limit the quietest one.
        color: root.limit.left > 0 ? Util.alpha(Commons.Color.popups.text, 0.12) : Util.alpha(bar.tint, 0.5)

        Rectangle {
          anchors.left: parent.left
          visible: root.limit.left > 0
          width: Math.max(height, parent.width * root.limit.left / 100)
          height: parent.height
          radius: height / 2
          color: bar.tint
        }
      }

      Rectangle {
        anchors.left: parent.left
        anchors.leftMargin: root.limit.paceLeft === null ? 0 : (parent.width - width) * root.limit.paceLeft / 100
        visible: root.limit.paceLeft !== null && root.limit.left > 0
        width: Style.space(2)
        height: parent.height
        radius: width / 2
        color: Commons.Color.popups.text
      }
    }

    PlainText {
      id: percent
      anchors.right: parent.right
      width: Style.space(64)
      horizontalAlignment: Text.AlignRight
      text: root.leftText(root.limit.left)
    }
  }

  Row {
    id: detail
    visible: root.measured
    anchors.left: barRow.left
    anchors.top: barRow.bottom
    height: warning.visible || quiet.text !== "" ? implicitHeight : 0
    spacing: Style.space(6)

    PlainText {
      id: warning
      visible: root.status === "usedUp" || root.status === "runsOut"
      font.pixelSize: Style.font.caption
      text: root.status === "usedUp" ? root.strings.t("limit.usedUp")
        : root.status === "runsOut"
          ? root.strings.t("limit.runsOut").arg(Format.countdown(root.limit.runsOutAt - root.now)) : ""
    }

    PlainText {
      id: quiet
      font.pixelSize: Style.font.caption
      color: root.dim
      text: root.reset === "" ? ""
        : root.strings.t(warning.visible ? "limit.resets" : root.status === "lasts" ? "limit.lasts" : "limit.resetsAlone").arg(root.reset)
    }
  }

  HoverHandler { id: hover }

  PanelToolTip {
    visible: hover.hovered && text !== ""
    text: {
      var parts = []
      if (root.limit.resetsAt !== null)
        parts.push(root.strings.t("limit.resetsAt").arg(Qt.locale(Commons.I18n.formatLocale)
          .toString(new Date(root.limit.resetsAt * 1000), "ddd MMM d, HH:mm")))
      if (root.measured && root.limit.paceLeft !== null)
        parts.push(root.strings.t("limit.pace").arg(root.leftText(root.limit.paceLeft)))
      return parts.join("\n")
    }
  }
}
