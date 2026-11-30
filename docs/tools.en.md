# Using DualDock’s tools page

With the pointer over a horizontal Dock, swipe up or down with two fingers. On a vertical Dock, swipe left or right. Each complete swipe advances one page, so repeated swipes in either direction cycle between Apps and Tools. Scroll along the Dock to see more items on the current page. The menu bar page command works with a mouse. Flipping pages keeps the active app window in place. Each display tracks its own page. Choose Slide, Slide and fade, Crossfade, or Instant in **Settings → Dock → Tools Page**. Choosing a different effect previews one round trip in the settings window. With macOS Reduce Motion enabled, pages switch immediately.

Open **Settings → Dock → Tools Page → Edit**. Drag in widgets, move or remove them, change a card’s width (1–4 slots), or stack related cards. **Done** saves the arrangement for all displays. **Cancel** discards the draft.

<img src="images/tools-library-en.png" width="820" alt="Native tool shelf editor and widget library">

## AI quota cards

Open a card for its first reading. Pin a limit or model to show its balance and reset countdown in the Dock. The details show the reset time in your local time zone. When a provider supplies only a date, the card shows that date.

Each card can refresh hourly, every 5 hours (default), or manually. All displays share the latest reading, which also survives an app restart. In automatic mode, a visible card refreshes when its interval elapses or a quota period resets. Click the refresh arrow to fetch a new reading at any time.

- **Codex** reads the signed-in ChatGPT account’s limits. DualDock finds the desktop app’s bundled client first, then common CLI installations. If prompted, sign in to Codex and refresh the card.
- **Gemini · Antigravity** reads Gemini model quota from Antigravity CLI 1.1.11 or later. Run `agy` once to sign in, then click the card. The refresh button requests another reading. Pin a window to choose which one appears in the Dock.
- **Claude Code** reads the official CLI’s built-in `/usage` command on verified versions (2.1.332 in this release). A Claude.ai subscription is needed for plan limits. The CLI can return a recent cached result; **Read at** records the local read time. An explicitly connected status line can supply a labeled fallback. If the preview already installed the callback, choose **Connect Claude Code Status Line** in the released app to adopt its verified wrapper and preserve your original command. If verification fails, quit DualDock, disconnect the status line in the previous installation, quit it and reconnect in the release.
- **Cursor** asks which plan to query. The legacy Cursor CLI option is experimental and reads the official interactive usage screen. Sign in to the Cursor CLI with your Cursor account. Choose the X option only if Cursor and Grok use the same X Subscription. A missing allowance is shown as unavailable. A reset date is displayed with the precision supplied by the service. Paid Cursor balances and reset dates were not verified against a live subscriber in this release. [Cursor plan details](https://cursor.com/help/models-and-usage/usage-limits)

## Music, calendar and utilities

Click Music for album art, playback controls, seeking and the current playlist in Apple Music. Select a week or month in Calendar, then pick a day to see its events. Calendar access is optional for browsing dates. System Status alternates between CPU and physical memory usage every 5 seconds. Open it for both percentages and a breakdown of physical memory and swap. The disk card shows free space. Open the focus timer, choose 5, 10, 20, 25 or 45 minutes, or enter a duration from 1 to 180 minutes. Click Start. While running or paused, the −5 min and +5 min buttons adjust only the current session. When time is up, a telephone ring plays for about six seconds and a card appears beside the Dock. Click Close to dismiss it or Start again for another session of the same length. The library also includes weather, Shortcuts and custom app, file or URL launchers. Weather data credits are available in About DualDock.

Settings live in `~/Library/Application Support/DualDock/`. The first upgrade gives detected preview settings priority and backs up an existing release configuration to the sibling `DualDock Backups/` directory. An old preview login item can be disabled separately in macOS Login Items.
