---
name: Tally
description: Shared visual language and native Mac client specification
typography:
  sans:
    fontFamily: DM Sans
    fontSize: 15px
    lineHeight: 1.45
    fontWeight: 500
---

## Overview

Open on machines. Give each machine one stable row per active provider. Shared subscriptions can be active on several machines. Show the same quotas in each place and use that machine’s login name. List subscriptions that are active nowhere once in Other accounts. On the web a row opens the account, and its “Use another account” button lists the alternatives for that provider on that machine. In the Mac app the row opens the alternatives.

The web implementation lives in `web/src`. The Mac dimensions below are in points and specify the native client to build. Keep the same information order, colors and words. Changes arrive as whole snapshots, so preserve selection, focus, scroll position and unfinished edits by ID.

## Themes

Use opaque sRGB colors. Follow the system by default. The monitor, moon and sun cycle System, Dark, Light. Persist the preference per client. Apply it before the first frame, including native controls and scrollbars. Change colors without fading the whole interface.

| Role | Light | Dark |
| --- | --- | --- |
| Page | `#EEF3FA` | `#090F1B` |
| Sheet, navigation, fields, machine heads | `#FFFFFF` | `#131C2C` |
| Raised, hover and table heads | `#F3F7FD` | `#1A2538` |
| Ink and identity 0 | `#182640` | `#F2F6FF` |
| Secondary text | `#485A73` | `#BACBE3` |
| Dividers | `#DCE4F0` | `#263349` |
| Control outline | `#B3C1D7` | `#576C8C` |
| Selected tab, primary fill | `#214FC3` | `#A6C5FF` |
| Selected tab background | `#E4ECFF` | `#293E68` |
| Errors, destructive text and 10% left or less | `#A62934` | `#FF9B9B` |
| Meter track | `#E1E7F1` | `#2F3C54` |
| Remaining | `#087668` | `#6BE1C7` |
| Forecast shortfall above 10% | `#935407` | `#FFCA69` |
| Focus, selected day, identity 1 (blue) | `#365DCC` | `#8FB4FF` |
| Identity 2 (magenta) | `#AE2387` | `#FF8CDB` |
| Identity 3 (citron) | `#767506` | `#E1E968` |
| Identity 4 (violet) | `#724BBC` | `#C4A3FF` |
| Identity 5 (sky) | `#00749F` | `#57D3FF` |

Use the server’s six indexes across all machines. Identity colors distinguish accounts of one provider. Never change them to signal usage. Draw the provider logo in the identity color on Sheet tinted 9% with that color. The glyph takes 64% of the tile width. Web tiles are 36 square with radius 11, or 30 square with radius 9 below 400 px. Activity uses a neutral glyph on Raised. Use the fitted paths in `web/src/logos.json` and `Theme.glyph`: Anthropic for Claude, OpenAI for ChatGPT, xAI for Grok, the G for OpenCode Go and the general OpenCode mark for Console and API.

Use the login integration for the name and glyph in machine rows, the chooser and failover. The subscription provider determines the quota source. An `opencode-go` login is “OpenCode Go”. An `opencode` subscription is “OpenCode Console”, even though it reads Go quotas. An `opencode` key is “OpenCode API” and bills per token. Follow `web/src/connections.ts` for the mapping. In Other accounts and details show distinct connection names across all logins. If a subscription has more than one, label each machine action with the connection too. Keep the account name unchanged, even if both rows say “Primary”.

## Typography

Web preloads the bundled Latin variable face in `web/public` with optional display and a system fallback. For Mac use SF Pro Text, SF Pro Display at 20 pt and above, SF Mono for pairing codes. In both, use tabular figures for quantities, percentages, times and prices. Never truncate a number. Use the viewer’s locale for dates and money. Preserve names as entered, wrap long identifiers anywhere, and keep names selectable in details.

| Role | Web px at 16 px default | Mac pt / line height | Weight |
| --- | --- | --- | --- |
| Page title | 25.6 to 32 | 24 / 29 | 700 |
| Group or sheet title | 20.32 | 17 / 21 | 700 |
| Account or machine | 16.5 / 19 | 14 / 18 | 700 |
| Quota | 20.25, 18 below 24 em | 17 / 20 | 600 normal, 750 low or forecast |
| Body | 15 | 13 / 18 | 500 |
| Button | 13.95 | 13 / 18 | 650 web, semibold Mac |
| Time, plan, secondary text | 12.9 | 12 / 16 | 500 |
| Activity total | 19.2 to 32 | 24 / 29 | 700 |
| Pairing code | 25.6 | 22 / 28 | 600 |

Headings use −0.025 em tracking, quota figures −0.04 em, body normal. Scale text with accessibility preferences. Let rows grow as content wraps.

## Layout

Use 4, 6, 8, 10, 12, 14, 16, 20, 22, 24 and 32 units. Pair icon and label at 6, controls at 8, identity and label at 10, heading and list at 12, form rows at 14, sections at 22. On the web cap the shell at 76 rem, with gutters of 3% of the viewport clamped to 12–32 px and at least the safe area. Reserve the scrollbar gutter. The 68 px header holds the logo and wordmark, three centered destinations, refresh and appearance. Below 44 em move destinations to a fixed bottom bar above the home indicator and reduce the header to 56 px. Keep the last control clear of the bar and keyboard.

Extend the header to the actual scrollbar. Reserve a scrollbar track even on short pages and compensate for its measured width while a modal locks scrolling. Start 26 px below the desktop toolbar. Use as many 510 px minimum machine columns as fit, equal widths with 20 px gaps. For one machine at 44 em or wider, center Accounts and Machines in a 52 rem shell. Put the computer symbol and machine name on Sheet with a hairline below. Keep Offline at the trailing edge. Below 44 em start 12 px below the header and stack machines with a 14 px gap.

Web Accounts gives each active login and each Other account the same layout. Inset 16 px vertically and 20 px horizontally, reducing horizontal insets to 15 px below 44 em and 12 px below 24 em. The 44 px heading holds the tile, name above integration and plan, reading issue and disclosure. Combine names without duplication: “Claude Team Premium”, “ChatGPT Pro 20x”, “OpenCode Go” and “SuperGrok”. Use end ellipsis for names, middle shortening for email addresses and the full name in details and accessibility labels.

Put a tag after every account name. “In use” with a check, Sheet on Remaining, marks a machine’s active account. “2 pinned threads”, Accent on Wash, marks an account that is active nowhere but that threads are pinned to, archived threads left out. “Not in use”, Secondary with a hairline, marks the rest. Cards in Other accounts have no fill or shadow. The tag moves under a long name.

“Use another account” sits at the trailing edge under the limits, beside extra usage, credits and banked resets. It is the only switch on the page, and it opens the list with the account in use first. Leave it out when the machine has no other account for that provider. Fill it with solid Accent when the ranking below finds an urgent switch. Below 44 em also show one line above the machines for each urgent switch except one on the first account. Keep machine order. Pair “Work on Devbox: out in 5m” with the same button. Use “3% left” without a forecast or “empty” at zero.

On web, show every quota window in provider order on the page, in the chooser and in details. Separate windows by 12 px. Give the name 21% of the row, the trailing figure 3.8 em and the meter the remaining space. Labels longer than 14 characters get a full line above the meter. Under each meter put “Resets in 2h 6m” at the start and any forecast at the end. At zero put “Back in 2h 6m” alone at the end in bold low color. In details append the exact date and time after a comma. Give that timing line the full row on phones. Follow the windows on the page with the available extra usage and limit, credits, banked reset count and reading age at five minutes or older. Omit unknown amounts and disabled extra usage. A key shows “Billed per token” without a meter.

### Mac menu bar

Use `assets/brand/TallyTemplate.svg` at 18 × 18 pt as a one-color template without a tile. Four upright strokes crossed by a rising slash form a tally of five. The app and header use white uprights and a mint `#76EFD2` slash on flat navy `#233759`. Give the header tile a `#607599` hairline in dark mode. `assets/brand/icon.svg` uses a 32-unit grid. The web header uses the same drawing. `web/src/icons/favicon.ico` holds it at 32 and 48 px, and `small.svg` at 16 px. The page links no SVG icon, because Chrome shrinks one to 16 px and blurs the strokes. The build puts a content hash in the address of every icon the page and its manifest link, because browsers keep an old icon for as long as its address stays the same. `app.png` is the opaque 1024-square export with square corners. Use `assets/brand/small.svg`, whose strokes sit on whole pixels, for 16 px images. `/favicon.ico` and `/apple-touch-icon.png` also exist for browsers that ask for those names directly.

Keep one 26 pt wide Tally item. For each ID in `pins` in order, add a separate variable-length status item: 4 pt horizontal padding, 16 pt identity-tinted provider glyph, 4 pt gap, 11 pt semibold monospaced digits in system label color. Reserve bold figures for low and forecast states. Draw old readings at 65% opacity. Stack the shortest overview window above the lowest remaining other overview window, breaking ties in server order. Center a single value vertically. Reserve a 34 pt column for `100%`. Use `API` for per-token keys, `?` for missing data and `!` beside predicted shortfalls only. Never show a passed reset as a fresh value. Include the account, named windows, forecast, reset and active machines in the accessibility label and tooltip. Clicking a pin opens its account, clicking Tally opens Accounts. Secondary click opens Settings…, Refresh usage and Quit Tally.

### Mac popover

Anchor a transient `NSPopover` below the clicked status item. Width 416, height the lesser of 620 and the screen’s visible height minus 24. Use a 52 pt fixed toolbar, scrolling body with 12 pt gutters and a 44 pt fixed footer. Toolbar: 24 pt tile, 8 pt gap, Tally at 17 pt bold, flexible space, 30-square refresh and appearance controls. Footer: Activity, Machines, flexible space, Settings… and Quit. Open the corresponding settings pane for the first three actions. Escape returns from details first, then dismisses the popover. Keep it open through confirmations.

Use a Sheet group per machine, separated by 10 pt. Give each a 34 pt Sheet header with a hairline below, 16 pt machine icon, 8 pt gap, 14 pt bold machine name and optional Offline at the end. Each provider row has a stable machine ID plus integration key, 52 pt minimum height and 1 pt divider. At 416 pt the 392 pt group uses 12 pt insets and four columns: 30 pt tile, 128 pt account and provider, 172 pt limiting quota, 14 pt disclosure, gaps 8. Reserve 48 pt for the 17 pt figure, then 6 pt and a 106 × 12 pt meter. Below, show the window and time. If the lowest differs, add a 16 pt line for its label and percent. In urgent rows replace the disclosure with a 72 pt action, shortening the quota column to 114 pt and its meter to 60 pt. Follow the last machine with Other accounts using the same grid at 46 pt minimum. Omit an empty Other accounts section.

Open the machine chooser in place, with Back at the leading edge and “Claude on Laptop” as title. Keep the 52 pt toolbar and 44 pt footer fixed. Show the current account first with all overview windows. For each alternative show the limiting window, plus the lowest when different. Inset each candidate 12 pt vertically. A 32 pt tile, flexible name over status and chevron open details. Only alternatives have a 64 × 30 pt Use button, accessible as “Use Work on Laptop”. Stack windows at 22 pt per line with 88 pt name, 104 pt meter, 44 pt figure and 104 pt time, gaps 8. Back restores scroll and keyboard focus. A successful switch returns directly to the unchanged machine slot.

### Mac settings window

Use a single resizable 840 × 620 window, minimum 680 × 480, centered on first open. Restore its frame. Use a 164 pt sidebar, 12 pt inset, 32 pt rows, 8 pt icon gap and 16 pt system symbols. Order: General, Accounts, Activity, Machines. Use the active background and check-free semibold active label for selection. Give the independently scrolling content 24 pt margins and 20 pt group gaps. Keep the title and actions on the same baseline. Command-comma opens General. Command-W closes settings without quitting.

General contains Appearance (System, Dark, Light), server address, access and Sign out. Accounts uses the popover list with the selected account opening in place; put the pin and color controls before warm-ups. Activity uses the web layout below. Machines stacks full-width machine sections with disclosures. Show pairing and linking as attached sheets, 420 pt wide, 20 pt padding, 14 pt gaps. Return focus to the invoking control after dismissing a sheet.

In Mac settings, Machines uses 16 pt between groups. Within each group give the heading the 20 pt machine icon, 17 pt machine name and trailing 12 pt Connected or Offline label with a connection symbol. Put secondary machine details, Edit and Unlink on the next line. Use 52 pt minimum disclosure rows: 30 pt identity tile, account above integration, flexible space, saved rule summary with up to 40% of the width, 14 pt chevron. An expanded rule sits on Raised with 14 pt insets and 10 pt gaps. Use a native switch, an 80 pt numeric field with percent suffix, 38 pt numbered rows with handles and accessible move and remove buttons, a natural-width Add account menu at the leading edge and Save failover at the trailing one. Show billing warnings and switch history within the rule. Use the same eligibility and wording below. Leave paired clients at the end with secondary metadata and trailing actions.

In Mac settings, Activity uses a trailing machine picker and a four-period segmented control. The total token count uses 30 pt bold tabular figures and takes 3/7 of the summary width. Requests and estimated cost use 18 pt semibold and each takes 2/7. Separate with hairlines. Use a 124 pt daily chart and a single accessible adjustable day selector. Keep the exact day reading above the chart. Use the same slanted mask, selected column treatment and totals as the web. The breakdown has 40 pt rows, 24 pt neutral provider marks, and columns of 30%, 22%, 16%, 16% and 16% for label, token share, tokens, requests and estimated USD. At pane widths below 580 pt, use the two-line web layout.

## Elevation and shapes

Use a 17-unit group radius, 9 for controls, 1 for tally strokes. Borders are 1 unit. Group shadows are `0 1px 2px #0D1E4110` and `0 12px 28px -16px` in `#10264936` light or `#00000099` dark. Add a 1 px inner top highlight `#FFFFFF0C` in dark mode. Use `#05162280` for the web backdrop and a 20 px down, 60 px blur shadow in that color. Use native window shadows on macOS. Portal every dialog to the document body. Web dialogs cap at 520 px or 94% width and 90 dynamic viewport height; phones use a full-width bottom sheet capped at 94%, top corners 20 px. Keep the close control visible while scrolling. Errors and confirmations inside a dialog have their own footer outside the scroll area. Escape closes only the top dialog and restores focus.

## Components and state

- **Buttons:** Sheet, control outline, Ink; primary uses Active text as fill with Sheet lettering. Destructive actions use warning text and repeat the action verb in confirmation. Disabled controls use secondary text on Raised. Hover uses Raised with active text. Keyboard focus uses a 2-unit blue ring with 2-unit gap. Web minimum 36 px tall, 44 × 44 on touch. Native minimum 30 pt. Icons use 1.8 strokes in a 24-square view box at 18 units. Give every icon-only control an action name.
- **Inputs:** 7 × 12 px padding, 16 px type on touch. Use native selects, time and numeric fields. Switch track 40 × 24, thumb 18, 3 inset, 16 travel. Off is Raised with a 1.5 border and the thumb in Secondary. On fills with Active text, with a Sheet thumb. Color options have a 28-unit circle in a 44-square target; selected adds a 2-unit ring with 3-unit gap and a check.
- **Quota:** `web/src/quota.ts` owns the ranking, limiting window and time rules. Compact summaries use overview windows plus windows with a forecast. Lead with an exhausted window (the one that returns last when there are several), then the earliest predicted shortfall, otherwise the lowest remaining percent. If different, also give the lowest window’s name and percent. Floor positive percentages to whole numbers, using `<1%` below one. Show `?` for missing or passed readings. Use “out in 5m” for a forecast, “may be out” after it, “back in 2h 10m” at zero, otherwise “resets in 2d 22h”. Use “Reset passed” after expiry. Round up to minutes, then show the two largest units. Show exact reset dates in details.
- **Meter:** lean 14 degrees from vertical. On the web draw one group of five per 30 px, rounded to the nearest group, at 16 px high or 14 px on phones. Use 2 px gaps with 3 px extra after each fifth. Compact Mac meters use 20 strokes at 12 pt high, 10 below 94 pt wide, with 1.5 pt gaps and 3 pt extra after each fifth. Both round to whole strokes, with at least one for any positive allowance. For ordinary allowance use Ink at 600 with Remaining at 80% opacity over Track. At 10% or less use full-strength low color for the strokes, number and forecast; otherwise use full-strength amber for a forecast. Keep the separate reset time secondary.
- **Reading:** keep the last known percentage in Secondary and use Secondary at 50% opacity for the meter when stale, signed out or failed. Put the issue in the account heading on web and beside the window name in the compact popover. A failed reading or a needed sign-in uses the low color, a stale one stays secondary. While the connection is lost, mute every meter and show a single web banner. Keep failure and sign-in messages visible. Replace expired numbers with `?`. Show server errors verbatim in the chooser or details. Only show a separate login name when different.
- **Ranking:** sort inactive subscriptions with fresh readings by their lowest remaining percent descending. Put predicted shortfalls after healthy accounts, followed by exhausted accounts, then uncertain, stale, failed or signed-out accounts. Break ties by label. Finish with “API keys bill per token”. Label the first usable nonempty candidate “Best available” and fill only its “Use” button. A switch is urgent, and the Mac app offers “Use Work” directly in the active row, only at 10% or below or with a shortfall within five hours, when the recommendation improves the ranking and is itself outside that danger threshold.
- **Switching:** confirm API keys with the per-token consequence and “Use API key”. Keep pinned threads unchanged. On success retain the row, move its new identity up 5 units over 170 ms and reveal the new tally strokes left to right over 200 ms in parallel. Restore focus to that machine and provider. Center the outcome at the bottom, 18 px above the safe area on desktop, 80 px above it on phones, or 12 pt above the native popover footer. Keep 6 px of vertical clearance around Undo. Offer Undo only while the previous subscription remains usable and the new login is still active. Never undo to a key. Disable duplicate submissions. Errors persist; ordinary confirmations expire after 4 seconds, Undo after 10 seconds. Pause while hovered, focused or hidden.
- **Account:** place mark, full name and plan together in the sticky heading. Web details show “Resets in 2h 10m, today at 7:15 PM”. Mac details use a separate “Resets today at 7:15 PM” line. Include the year only outside the current year. Show “Updated 6:47 PM” once and next attempt only for stale or failed readings. Follow with machine logins and switches, banked resets, Color, Pin to Mac menu bar, Warm-ups and Same account. Share color and pin changes immediately. Only offer matches of the same kind and provider. Separate the chosen merged ID. Warm-ups require a signed-in sender, model and optional earliest local time; display sender, last attempt, next attempt and message. Block changes while the current sender is offline.
- **Banked resets:** fetch credits on “Show 2 banked resets”, adapting the count and singular. Show title and expiry or “Expiry unknown”. Include IDs only to distinguish otherwise identical credits. “Use reset” opens a confirmation naming the account, credit and expiry. Explain that one credit restores eligible limits and cannot be recovered. Cancel is safe. Only “Spend one reset” sends the request. Persist the operation UUID, machine and credit before sending. Follow `reset.ts` for refusals and retry on the same machine under the same UUID. Block new requests while pending. For unknown outcomes say that a credit may have been spent. “Acknowledge unknown outcome” only acknowledges. Another attempt requires fresh confirmation.
- **Activity:** default 7 days and all machines. Keep Today, Yesterday, 7 days, 30 days in order. Show exact tokens including caches and reasoning, requests and estimated USD at API prices. Use 3:2:2 columns for totals, with the token figure at 1.9–2.55 rem and secondary figures at 1.45 rem. On phones the token count spans the row. Show requests and estimated cost side by side underneath. Use zero-based bars, 140 px high on desktop or 110 px on phones. Each bar takes 68% of its day, capped at 54 px. Use 56% Secondary mixed into Sheet. Mask seven-day bars with 4 px strokes and 2 px gaps leaning 14 degrees. Leave 30-day bars solid. Highlight the selected bar in blue over a 6% blue tint. Show Provider, Model and Day tables with end-aligned numbers and each row’s percent of total tokens to one decimal. Order providers and models by cost, unpriced last. Use neutral provider glyphs. Sum each machine’s local days. The API has no account attribution. Never infer it from the current login or describe an estimate as a charge.
- **Machines:** show active login above the integration beside its identity tile. Show “Failover off” or “At 2%, try Work 2” at the trailing edge. Preview `nextLoginId`, which the server works out. API keys are eligible only when listed. An active key shows “Failover on” because the API does not say who chose the key. Default off at 2% left. Accept 0–50. Show last switch and reason, inline errors, “Switch failed” above the summary or “No backup ready” in the row, drag handles and move and remove buttons. Warn about per-token billing in the picker and on a tinted amber line above Save failover. Require at least one target when enabled. Save explicitly.
- **Access:** link by address and full code from the other server. Confirm unlink and revoke by name. Pair a device defaults to read-only; allow full. Show the one-use code, its expiry and where to enter it. Never offer a loopback address to another device. Identify the current client and use Sign out for it. Sign-in accepts the 8-character code from `tally pair` with or without the separator. Strip the `#code` fragment immediately. Store the Mac client token in Keychain; the web uses a session cookie.
- **Continuity:** start with “Connecting…”. With no accounts, direct the person to sign in through OpenCode and refresh. Keep old data on lost SSE, mark it old, disable writes and reconnect automatically. A disconnected machine retains its last readings and accepts no queued commands. Read-only sessions hide client administration and disable writes. Allow sign-out. Preserve status words alongside colors.

In Activity, fill the selected period with Ink and use Sheet lettering. Hover, tap or focus the chart to read the date and exact token count 10 px above the plot. Arrow keys change the selected day. Its bar turns blue in place of the latest day. State how many requests lack prices directly below the chart. Inset select chevrons 12 px from the trailing edge. On phones give the outer table cells 14 px side padding.

Show a machine’s own `name` and `icon` wherever it appears. The icons are Laptop, Desktop, Mini PC, Workstation, Server and Cloud; on the Mac use `laptopcomputer`, `desktopcomputer`, `macmini`, `macstudio`, `server.rack` and `cloud`. Edit in the machine heading opens “Name and icon”: a name field whose placeholder is `defaultName`, the note “Leave it empty to use guhost01.”, the six icons with their labels in a 3 × 2 grid, and Save. It works for linked machines too and is disabled while one is offline. Start the secondary details with the default name when another one is chosen. Keep Unlink in the machine heading and Sign out beside the current client. Show last seen when offline and surface OpenCode problems. In read-only mode place Sign out below the machines.

## Motion and words

Use `cubic-bezier(0.23, 1, 0.32, 1)` or SwiftUI’s matching timing curve with explicit durations. Press to 97% in 100 ms and release in 150 ms. Switch thumbs and disclosure chevrons take 150 ms. Chart bars transform from their current value over 180 ms, and Mac meters fill stroke by stroke in the same time. Web meters change at once. Web dialogs enter from 12 px below at 99% scale, moving for 200 ms while opacity settles in 150 ms. Toasts use the same travel without scale. Dismiss immediately. Keep navigation, number updates, keyboard focus and initial rows still. Under Reduce Motion use immediate changes. VoiceOver reads named values and the result of a command once.

Use sentence case and preserve provider spellings: Claude, ChatGPT, OpenCode, OpenCode Go, Grok. Prefer “Use on Laptop”, “Sign in”, “Sign out”, “Link machine”, “Pair a device”, “Save failover” and “Separate”. Use a plain verb for every consequence. No decorative dots, emoji, hype or em dashes.
