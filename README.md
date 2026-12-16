# IceMagicPanel

[简体中文](README.zh-CN.md)

IceMagicPanel is a macOS floating panel for checking your IceMagic balance, usage, and output speed at a glance. It also estimates the cost of local Codex sessions by task, project, and model.

Current version **1.0.32** · macOS 13 or later · Apple silicon

## Preview

The floating panel and seven-day usage trends, rendered from the app with sample data.

<img src="docs/images/panel.png" alt="Floating panel with balance, output speed, daily spend, and token usage" width="300"> <img src="docs/images/trends.png" alt="Seven-day spend and token usage charts" width="300">

## Features

- **Floating panel** — View your balance, today's spend and token usage, and recent trends. Drag, lock, or pin the panel as needed.
- **Usage trends** — Browse seven-day spend and token trends, choose a time range for spending details, and review charges by model.
- **Output speed** — Select a key by name in the menu bar. The panel shows the latest eligible request's tokens per second. Hover to see a weighted average for the five minutes before the last refresh when the records cover the full window.
- **Refresh controls** — Choose a 1, 5, 15, 30, or 60-minute interval, or refresh immediately. Speed checks follow panel refreshes and request at most two pages of 10 records.
- **Local Codex costs** — Browse estimates by task, project, and model over presets or a custom date range. Server reconciliation applies to one configured key, and any difference stays unallocated.

## Build and run

Install Xcode or the Xcode Command Line Tools on an Apple silicon Mac. Run these commands from the repository root.

```sh
./scripts/build-app.sh
open .build/IceMagicBuild.noindex/IceMagicPanel.app
```

Sign in with your IceMagic account in the panel. Use the menu bar to choose the key for speed checks. The build script uses the local IceMagicPanel signing identity when available and otherwise applies an ad hoc signature.

The [release page](https://github.com/asd1577644848-max/IceMagicPanel/releases/tag/v1.0.32) provides source archives for building on your Mac.

## Data and privacy

IceMagic requests use your signed-in session. The app stores session credentials in macOS Keychain and keeps the local usage ledger in `~/Library/Application Support/cn.icemagic.panel/`. Codex session files are read on the Mac. Task titles, project paths, and prompts stay on the Mac.

Local estimates use recorded price versions and confirmed multipliers. Historical records retain their pricing basis. When server charges and local estimates differ, the gap is shown separately.

## Development

```sh
swift test
swift test -c release
```

The standard test run uses local fixtures. Tests that inspect real session files or a reference ledger require explicit opt-in. The [Chinese guide](README.zh-CN.md#维护说明) includes module and reconciliation details.
