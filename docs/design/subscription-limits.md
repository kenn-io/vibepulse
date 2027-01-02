---
type: Explanation
title: Subscription limits
description: How VibePulse reads what is left of each subscription and estimates when it runs out.
generated: { by: claude-code/claude-opus-5-6, at: "2026-12-23T20:52:13Z" }
---

# Subscription limits

VibePulse can show how much of a Claude Code, Codex, or Antigravity subscription
is left, when it resets, and whether it will run out first. Each provider is off
until it is turned on in Settings. agentsview remains the only source for spend.

## Reading the limits

`LimitReader` asks each vendor's own command-line tool, which uses its own
login. VibePulse never reads, copies, or refreshes a login, which rules out
providers that offer no such command.

| Provider | Command | Where the numbers come from |
|---|---|---|
| Claude Code | `claude -p /usage --output-format json --safe-mode --no-session-persistence` | `cachedUsageUtilization` in `~/.claude.json` |
| Codex | `codex app-server`, method `account/rateLimits/read` | The answer |
| Antigravity | `agy usage --json` | The answer |

None of these start a model turn or save a session, so checking uses none of the
limit and agentsview counts nothing.

**Claude Code** answers `/usage` in prose, and when it cannot reach the server it
repeats old numbers without saying so. It also saves the server's structured
answer, the time it was fetched, and the account it belongs to. VibePulse runs
the command to bring that copy up to date and then reads only the copy, so an old
reading shows its real age. Numbers saved for another account are ignored. If a
version of Claude Code sends `/usage` to the model instead of answering it, VibePulse
stops asking until the provider is turned off and on again or the app restarts.

**Codex** exits without answering if its input closes, so `CommandRunner` keeps
the input open until the answer arrives and then closes it.

**Antigravity** leaves a remaining fraction of zero out of its JSON. The same
output has a text row with the percentage, which is used instead. A limit with
neither is left out rather than shown as empty or full.

Antigravity can also sign in through Vertex AI, which bills by use and has no
limits. The choice comes from the environment of the shell that starts `agy`, so
VibePulse cannot see it, and `agy` would report the Google account's subscription
instead. **Antigravity sign-in** in Settings says which one is used. With Vertex
AI, `agy` is never run and the menu says **Billed by use**.

## Estimating when a limit runs out

`LimitWindow.forecast` divides the share used by the time since the window
started, and assumes the rest goes at that speed. It compares the result with the
reset time:

- **Runs out in 2d · resets in 5d** when the limit would end first.
- **Lasts until reset in 5d** otherwise.
- No estimate during the first 3% of a window, when a few minutes of work would
  project to running out almost at once, when nothing has been used, or when the
  provider gives no window length or reset time.

Speed is measured at the time of the reading, not the time of display. Once the
estimated time passes without a new reading, the estimate is dropped. Once a reset
time passes, the old numbers are no longer shown.

## Showing the limits

The limits sit below the legend, because the dollar total, the selectors, and
the chart belong together. They get the screen height the rest of the menu
leaves and scroll beyond that, so the buttons at the bottom stay on the screen.

Each bar shows what is left, with a mark where an even pace would be. A bar that
ends short of the mark is being used too fast. Orange means the limit is
projected to run out before it resets, and red means it is used up. The text says
the same, so nothing depends on color alone. An untouched limit has a full bar.

The section is labeled **This Mac**, because spend can cover many machines while
the limits cover only the accounts signed in on this one.

## Refreshing and failures

`LimitsModel` is separate from the spend refresh and reads each provider on its
own, so a slow or failing one affects nothing else. Limits refresh whenever spend
does, including when the menu opens, but each provider is asked at most once a minute, whether or not it answered.

A failed read keeps the last numbers and shows the reason under them. The
exception is an account that is signed out or reports no limits, because the
numbers may belong to the account used before it. Numbers older than 10 minutes
show the time they were read. Turning a provider off stops its command and
forgets its numbers. Readings are kept in memory only, because a new one takes a
second or two after launch.
