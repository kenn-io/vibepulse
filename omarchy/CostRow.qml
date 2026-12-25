import QtQuick
import qs.Commons

// A series and what it cost.
Item {
  id: root

  property color swatch: "transparent"
  property string name: ""
  property string cost: ""

  implicitHeight: label.implicitHeight

  Rectangle {
    id: dot
    anchors.left: parent.left
    anchors.verticalCenter: parent.verticalCenter
    width: Style.space(8)
    height: width
    radius: width / 2
    color: root.swatch
  }

  PlainText {
    id: label
    anchors.left: dot.right
    anchors.leftMargin: Style.space(6)
    anchors.right: amount.left
    anchors.rightMargin: Style.space(8)
    anchors.verticalCenter: parent.verticalCenter
    text: root.name
    elide: Text.ElideMiddle
  }

  PlainText {
    id: amount
    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    text: root.cost
  }
}
