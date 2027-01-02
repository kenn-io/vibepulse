# VibePulse for Omarchy

What your AI coding agents cost today, in the Omarchy bar. The panel behind it
charts spend by agent, model, or machine for today, 7 days, 30 days, and 1 year,
and shows how much of your Claude Code, Codex, and Antigravity subscriptions is
left, when each limit resets, and whether it will run out first.

<p align="center">
  <img src="../docs/screenshots/vibepulse_omarchy.png" width="420" alt="The VibePulse panel open from the Omarchy bar, with made-up numbers">
</p>

It is tested on Omarchy 4.6, and needs a current
[agentsview](https://github.com/kenn-io/agentsview) with the `report usage daily`
command.

## Install

Link this folder into Omarchy's plugins and put the widget on the bar:

```sh
ln -s ~/code/vibepulse/omarchy ~/.config/omarchy/plugins/kenn.vibepulse
omarchy-shell shell rescanPlugins
omarchy bar put kenn.vibepulse --section right
```

`omarchy plugin add` does not work here, because it expects a plugin at the root
of a repository. After you update a linked plugin, run `omarchy restart shell`.

## Settings

Settings belong to the widget's entry in `~/.config/omarchy/shell.json`. A change
applies without a restart.

```json
{
  "id": "kenn.vibepulse",
  "limits": ["claude", "codex", "antigravity"],
  "refreshInterval": "15m"
}
```

| Setting | Default | Meaning |
|---|---|---|
| `limits` | `[]` | Subscriptions to show: `claude`, `codex`, `antigravity`. The tool of a provider that is not listed never runs. |
| `refreshInterval` | `"15m"` | `5m`, `15m`, `1h`, `4h`, or `1d`. Opening the panel also refreshes. |
| `hiddenAgents` | `[]` | Agents to leave out of every total, by the `id` that `vibepulse.py usage` lists. Their history is kept. |
| `agentsviewPath` | found automatically | The agentsview program. |
| `server` | local agentsview | URL of an AgentsView server to read instead, for example `https://archive.example.com`. |
| `serverTokenFile` | none | File that holds the server's bearer token. Needs HTTPS, except for this computer. |
| `includeAutomated` | `true` | `false` leaves out automated sessions. Needs `server`. |

## Use

- Left click opens the panel. Right or middle click refreshes.
- In the panel, Left and Right change the view, `g` changes the grouping, `r`
  refreshes, Up and Down scroll, Tab goes to the next panel, and Escape closes.
- To open it with a key, bind `omarchy-shell kenn.vibepulse toggle`.

The helper also works on its own, for scripts and agents. It prints JSON:

```sh
omarchy/vibepulse.py usage --cached   # stored spend, without a refresh
omarchy/vibepulse.py usage            # refresh first; --year reads 12 months
omarchy/vibepulse.py limits codex
```

It does not read `shell.json`. Pass the same settings as `--config JSON`. Spend for
a different `server`, `agentsviewPath`, `includeAutomated`, or timezone replaces
what is stored.

## How it works

`Service.qml` runs once for all monitors and calls `vibepulse.py`, which uses only
Python's standard library. The panels draw what it returns.

- **Spend** comes from agentsview and is stored in
  `~/.local/state/vibepulse/usage.json`. A refresh reads 30 days. The 1-year view
  reads the last 12 calendar months once a day.
- **Today** is drawn from the totals seen at each refresh, so its line starts at the
  first refresh of the day.
- **Limits** come from each vendor's own tool, which uses its own login. VibePulse
  never reads a credential. Checking starts no model turn, happens at most once a
  minute, and is kept in memory only. If a tool ever answers by using the model,
  VibePulse does not ask it again until you remove and restore the provider or
  restart the shell.
- A damaged `usage.json` is kept as `usage.damaged.json`, and the next refresh starts
  a new one.
- A failed refresh keeps the last numbers and shows the reason. Limits are the
  exception when you are signed out or the account reports none, because the numbers
  may belong to the account used before.

A `qmldir` file in this folder would hide its other components from the shell, so
shared code is in `Format.js` instead of a QML singleton.

## Change and check

```sh
mise run lint-omarchy
mise run test-omarchy
node --test omarchy/tests/format.test.mjs
omarchy plugin validate omarchy
```
