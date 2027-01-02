import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Format.js" as Format

Panel {
  id: root
  moduleName: "kenn.vibepulse"
  ipcTarget: "kenn.vibepulse"

  property var service: bar && bar.shell ? bar.shell.serviceFor(moduleName) : null

  readonly property var locale: Qt.locale(Commons.I18n.formatLocale)
  readonly property var report: service && service.hasUsage ? service.report : null

  readonly property bool vertical: bar ? bar.vertical : false

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // Later, because the bar sets `bar` before `settings`.
  onServiceChanged: Qt.callLater(pushSettings)
  onSettingsChanged: Qt.callLater(pushSettings)
  function pushSettings() {
    if (service) service.settings = settings
  }

  onOpenedChanged: if (opened && service) service.refresh(false)

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    // The reason is in the panel.
    text: root.service && root.service.error !== "" ? "󰀦" : "󰐰"
    labelText: root.report && !root.vertical ? Format.money(root.report.todayTotal, 2, root.locale) : ""
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.LeftButton) root.toggle()
      else if (root.service) root.service.refresh(true)
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)

    content: PanelContent {
      anchors.fill: parent
      service: root.service
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
    }
  }
}
