import QtQuick
import Quickshell.Io

// Spend and limits for every bar. A bar exists on each monitor, so the panels share this one
// instance instead of each running agentsview.
Item {
  id: root

  readonly property string helper: String(Qt.resolvedUrl("vibepulse.py")).replace(/^file:\/\//, "")

  // The widget's entry in shell.json. The widgets set it, because the shell tells them about edits
  // but leaves a service with the configuration it started with.
  property var settings: null
  // Compared as text, so that moving the widget or another setting does not start a refresh.
  readonly property string usageSettings: settings ? JSON.stringify({
    agentsviewPath: settings.agentsviewPath,
    server: settings.server,
    serverTokenFile: settings.serverTokenFile,
    includeAutomated: settings.includeAutomated,
    hiddenAgents: settings.hiddenAgents
  }) : ""
  // Stands for the timezone, which decides what counts as a day. QML sees a new one at once, but
  // sends no signal.
  property int utcOffset: new Date().getTimezoneOffset()
  property string day: new Date().toDateString()
  // What a report depends on. A report for any other context is not shown.
  readonly property string context: usageSettings === "" ? "" : [usageSettings, utcOffset, day].join()
  // The numbers of another source are never shown, not even while the new one is read.
  readonly property string source: settings ? JSON.stringify({
    agentsviewPath: settings.agentsviewPath,
    server: settings.server,
    includeAutomated: settings.includeAutomated,
    utcOffset: utcOffset
  }) : ""
  readonly property int refreshSeconds:
    ({ "5m": 300, "15m": 900, "1h": 3600, "4h": 14400, "1d": 86400 })[settings ? settings.refreshInterval : ""] || 900

  property string view: "today"
  property string group: "agent"

  property var report: null
  // Until something has been read, a total of zero would look like no spend.
  readonly property bool hasUsage: !!report && (report.updatedAt !== null || report.agents.length > 0)
  property string error: ""
  readonly property bool refreshing: current !== null && !current.cached
  readonly property var limitSources: [claude, codex, antigravity]

  property var current: null
  property var pending: null
  property real lastRefresh: 0

  onSourceChanged: {
    report = null
    error = ""
  }

  onContextChanged: {
    if (context === "") return
    // Stored usage shows at once. The helper has none for a source it has not read before.
    if (current) process.running = false // finish() then starts with the stored usage.
    else start({ cached: true, year: false })
    refresh(false)
  }

  function readClock() {
    var now = new Date()
    utcOffset = now.getTimezoneOffset()
    day = now.toDateString()
  }

  function setView(name) {
    view = name
    if (name === "year" && !(report && report.yearReady)) refresh(false)
  }

  // `force` also reads the year again, which otherwise happens once a day.
  function refresh(force) {
    if (usageSettings === "") return
    lastRefresh = Date.now()
    for (var i = 0; i < limitSources.length; i++) limitSources[i].refresh()
    enqueue({ cached: false, year: view === "year" && (force || !(report && report.yearReady)) })
  }

  function enqueue(job) {
    // Repeated opens while busy need one follow-up, which keeps an explicit request for the year.
    if (current) pending = { cached: false, year: job.year || !!(pending && pending.year) }
    else start(job)
  }

  function start(job) {
    job.context = context
    current = job
    process.command = ["python3", helper, "usage", "--config", usageSettings]
      .concat(job.cached ? ["--cached"] : [], job.year ? ["--year"] : [])
    process.running = true
  }

  function finish(output) {
    // Before `current` is cleared, so that a new day or timezone queues its refresh behind this job.
    readClock()
    var job = current
    current = null
    if (context === "") {
      pending = null
      return
    }
    if (job.context !== context) {
      start({ cached: true, year: false })
      return
    }
    var result
    try {
      result = JSON.parse(output)
    } catch (e) {
      result = { error: { message: "VibePulse's helper stopped unexpectedly." } }
    }
    if (result.error) {
      error = String(result.error.message)
    } else {
      report = result
      if (!job.cached) error = result.errors.join("\n")
      // The day changed since the year was read.
      if (!job.cached && !job.year && view === "year" && !result.yearReady && !pending)
        pending = { cached: false, year: true }
    }
    var next = pending
    pending = null
    if (next) enqueue(next)
  }

  Process {
    id: process
    stdout: StdioCollector { id: output }
    onExited: root.finish(output.text)
  }

  // Compares wall-clock times, so a refresh that came due during sleep is noticed within a minute
  // of waking. A new day or timezone changes the context, which refreshes by itself.
  Timer {
    interval: 60000
    repeat: true
    running: root.usageSettings !== ""
    onTriggered: {
      root.readClock()
      var now = Date.now()
      if (now - root.lastRefresh >= root.refreshSeconds * 1000 || root.lastRefresh > now)
        root.refresh(false)
    }
  }

  function limitEnabled(provider) {
    return !!settings && Array.isArray(settings.limits) && settings.limits.indexOf(provider) !== -1
  }

  LimitSource {
    id: claude
    provider: "claude"
    name: "Claude Code"
    helper: root.helper
    active: root.limitEnabled(provider)
  }

  LimitSource {
    id: codex
    provider: "codex"
    name: "Codex"
    helper: root.helper
    active: root.limitEnabled(provider)
  }

  LimitSource {
    id: antigravity
    provider: "antigravity"
    name: "Antigravity"
    helper: root.helper
    active: root.limitEnabled(provider)
  }
}
