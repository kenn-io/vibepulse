---
type: Explanation
title: Scrollable, value-sorted usage legend
description: How the usage legend sorts entries by cost and limits its height.
generated: { by: claude-code/claude-opus-5-5, at: "2026-11-12T02:33:04Z" }
---


# Scrollable, value-sorted usage legend

## Problem

The menu bar popover's two-column usage legend grew unbounded with the
number of agents, models, or machines being charted, pushing the rest of the
popover content down and off-screen once there were more than a handful of
entries. The legend also followed whatever order its underlying map
produced, not a stable, meaningful order.

## Behavior

The legend keeps its existing two-column item appearance. Entries are sorted
by descending total cost in every chart mode and aggregation mode (today,
7-day, 30-day; by agent, model, or machine); equal-cost entries break ties
by display name so the order is deterministic. Up to 16 entries (eight
two-column rows) show without scrolling, or 8 entries while subscription limits
are shown; a `ScrollView` wraps the grid and scroll indicators only appear once
there are more entries than that, so short legends stay compact and large ones
scroll within a capped height instead of growing forever.

Chart rendering, tooltip ordering, color assignment, totals, and data
collection are unchanged — only legend ordering and layout are affected.

## Implementation

`Sources/VibePulse/Utils/UsageLegendLayout.swift` is a small pure helper with
no SwiftUI dependency, so its rules are unit-testable directly:

- `sortedTotals(_ totals: [ToolTotal]) -> [ToolTotal]` sorts by descending
  `totalCost`, falling back to ascending `series.displayName` on ties.
- `maximumVisibleItems(showingLimits:)` is 16, or 8 while subscription limits
  take room above the chart, so the menu still fits a laptop screen.
- `visibleRowCount(for:maximumItems:)` computes the number of two-column rows
  for a given item count: `ceil(min(itemCount, maximumItems) / 2)`.

`MenuContentView` builds the same `ToolTotal` values it always did (via
`toolBreakdown`), pipes them through `UsageLegendLayout.sortedTotals` before
rendering, and wraps the existing `LazyVGrid` in a vertical `ScrollView`
whose frame height is `UsageLegendLayout.visibleRowCount(for:maximumItems:)` rows of a
fixed row height plus inter-row spacing. Scroll indicators are shown only
when the item count exceeds that maximum.
