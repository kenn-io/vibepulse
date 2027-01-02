import QtQuick
import Quickshell.Io

// What is left of one subscription. Each provider is read on its own, so a slow or failing one
// affects neither the others nor spend. Readings are kept in memory only.
Item {
  id: root

  required property string provider
  required property string name
  required property string helper
  property bool active: false

  // The last good reading. A failed read keeps it, with the reason in `error`.
  property var reading: null
  property string error: ""

  // Asking again would use up some of the limit.
  property bool costly: false
  property int unanswered: 0
  property real lastAttempt: 0

  onActiveChanged: {
    if (active) {
      refresh()
      return
    }
    process.running = false
    reading = null
    error = ""
    costly = false
    unanswered = 0
    lastAttempt = 0
  }

  // Every panel open asks for a refresh, so each tool is run at most once a minute.
  function refresh() {
    var now = Date.now()
    if (!active || costly || process.running) return
    if (lastAttempt <= now && now - lastAttempt < 60000) return
    lastAttempt = now
    process.running = true
  }

  function finish(output) {
    if (!active) return
    var report
    try {
      report = JSON.parse(output)
    } catch (e) {
      report = { error: { kind: "failed", message: "VibePulse's helper stopped unexpectedly." } }
    }
    unanswered = report.error && report.error.kind === "noAnswer" ? unanswered + 1 : 0
    if (!report.error) {
      reading = report
      error = ""
      return
    }
    error = String(report.error.message)
    if (report.error.kind === "usedTheModel") costly = true
    if (unanswered === 3) {
      costly = true
      error += " Paused, because each check can use some of the limit. To try again, remove "
        + provider + " from \"limits\" and add it back, or restart the shell."
    }
    // The account changed or was signed out, so the old numbers may belong to another one.
    if (report.error.kind === "noLimits" || report.error.kind === "signedOut") reading = null
  }

  Process {
    id: process
    command: ["python3", root.helper, "limits", root.provider]
    stdout: StdioCollector { id: output }
    onExited: root.finish(output.text)
  }
}
