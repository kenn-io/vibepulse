// Rules for what the panel shows that depend on the moment it is drawn. Plain functions without
// Qt, so that tests/format.test.mjs can run them.

// Evenly spaced round values from zero that cover `maximum`.
function axisTicks(maximum) {
  // Below this, rounding would make every step zero.
  if (!(maximum > 1e-9)) return [0, 1]
  var rough = maximum / 4
  var power = Math.pow(10, Math.floor(Math.log(rough) / Math.LN10))
  var step = [1, 2, 2.5, 5, 10].map(function(n) { return n * power })
    .find(function(n) { return n >= rough * (1 - 1e-9) })
  var ticks = [0]
  for (var i = 1; ticks[ticks.length - 1] < maximum * (1 - 1e-9); i++) ticks.push(i * step)
  return ticks
}

// The index of the time closest to `time`, or -1 without any.
function nearest(times, time) {
  var best = -1
  for (var i = 0; i < times.length; i++)
    if (best < 0 || Math.abs(times[i] - time) < Math.abs(times[best] - time)) best = i
  return best
}

// The index of the slot that `time` falls in. Each slot ends where the next one starts.
function slotAt(times, end, time) {
  if (times.length === 0 || time < times[0] || time >= end) return -1
  var index = 0
  while (index + 1 < times.length && times[index + 1] <= time) index++
  return index
}

function countdown(seconds) {
  // Times come from outside, and an absurd one must not fill the panel.
  var minutes = Math.floor(Math.min(Math.max(seconds, 0), 999 * 86400) / 60)
  var days = Math.floor(minutes / 1440)
  var hours = Math.floor(minutes / 60) % 24
  if (days > 0) return hours > 0 ? days + "d " + hours + "h" : days + "d"
  if (hours > 0) return minutes % 60 > 0 ? hours + "h " + minutes % 60 + "m" : hours + "h"
  return minutes > 0 ? minutes + "m" : "<1m"
}

// Rounded down, so that 0% and 100% are never shown too early. -1 stands for less than 1%.
function wholePercent(percent) {
  if (percent > 0 && percent < 1) return -1
  // Fractions such as 0.29 are a hair below the whole percent they stand for.
  return Math.floor(percent + 0.000001)
}

// What can be said about a limit now: "resetPassed", "usedUp", "runsOut", "lasts", or "" when
// there is too little to go on.
function limitState(limit, now) {
  if (limit.resetsAt !== null && limit.resetsAt <= now) return "resetPassed"
  if (limit.left <= 0) return "usedUp"
  // Only a new reading can tell whether an old estimate came true.
  if (limit.runsOutAt !== null) return limit.runsOutAt > now ? "runsOut" : ""
  return limit.lasts ? "lasts" : ""
}

// Dollars with the separators and digits of `locale`, a QML locale.
function money(value, decimals, locale) {
  return "$" + Number(value).toLocaleString(locale, "f", decimals)
}
