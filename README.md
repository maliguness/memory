# Memory

A lightweight macOS menu bar app that explains what is using your memory and lets you close things after you confirm.

[Türkçe](README.tr.md)

> **Beta.** Built for personal use. It can quit apps and end processes, so use it at your own risk. **The interface is in Turkish only.**

## Features

- Memory pressure, RAM usage, compressed memory and swap.
- Processes grouped by app and project.
- Claude Code Desktop sessions with title, PID, child processes, memory and state.
- Suggestions for what could be closed. Nothing is closed automatically; every close asks first.
- ChatGPT/Codex process chains, system components and Memory itself are protected.

Deliberately disabled: quitting the whole Claude app and ending a single Claude Desktop session.

## Privacy

- No data leaves your Mac.
- Command arguments, environment variables, keys and conversation content are not stored or shown.
- Claude session records are only read, never written.
- Preferences are kept in `~/Library/Application Support/local.maligunes.Memory/`.
- Full Disk Access is optional. No root privileges.

## Requirements

A Mac with Apple Silicon and macOS 27.

## Install

Download the zip from [Releases](https://github.com/maliguness/memory/releases), unzip it and move `Memory.app` to Applications. It appears in the menu bar, not in the Dock.

## Build from source

Needs Xcode.

```bash
xcodebuild -project Memory.xcodeproj -scheme Memory -configuration Release -derivedDataPath .build/DerivedData build
```

The app is written to `.build/DerivedData/Build/Products/Release/Memory.app`.

Tests: `zsh Tests/run.sh` (only ends test processes it started itself) and `zsh Tests/panel.sh`.

## Known limits

- The chip temperature is read through IOKit HID functions that are not documented in the SDK; where they are unavailable only the thermal state is shown.
- Ending processes uses `proc_signal_with_audittoken`, which is not documented in the SDK. If it is unavailable, the close is refused. The app is therefore not suitable for the App Store.
- An app that is opened and left between two samples, with its notification missed, may be counted as unused.

## License

[MIT](LICENSE)
