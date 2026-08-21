<p align="center"><img src="assets/icon-1024.png" width="128" alt="MyWaveBar icon"></p>

# MyWaveBar

[![build](https://github.com/meduzkin/mywavebar/actions/workflows/build.yml/badge.svg)](https://github.com/meduzkin/mywavebar/actions/workflows/build.yml)

> Compact macOS menu-bar player for Yandex Music «Моя волна» (My Wave). One Swift file, zero dependencies, universal binary (Apple Silicon + Intel).

🇷🇺 [Русская версия](README.ru.md)

![MyWaveBar demo](docs/demo.gif)

A tiny native player that lives in your menu bar:

- **Menu bar**: play state icon + elapsed time (compact by default; track title optional via right-click menu).
- **Left click** — dark popover: blurred cover-art background, artwork, seekable progress bar, prev / play / next, like ❤️ / dislike 👎 (dislike also skips), volume.
- **Track radio** — the radio button starts a wave seeded by the current track («слушать похожее»); press it again to reset the filter and return to your regular My Wave.
- **Full browser mode** — the ↗ button (and a menu item) opens the current track's page on music.yandex.ru in your default browser, pausing local playback so the two don't overlap.
- **Pin button** — detaches the popover into a floating always-on-top desktop widget (position is remembered; closing it re-docks to the menu bar).
- **Right click** — menu: restart wave, pin/unpin, tray display mode, launch at login, change token, quit.
- **System Now Playing integration** — media keys, AirPods controls and the Control Center widget all work.
- Sends rotor feedback (`trackStarted` / `skip` / `trackFinished`), so your wave adapts exactly like in the official client.
- **Self-updating** — checks GitHub Releases every 6 hours; one click in the right-click menu downloads the new version, swaps the bundle and relaunches.

UI language is Russian (so is the target audience of Yandex Music).

## Install

Requires macOS 13+ and an active Yandex Plus subscription.

Build from source (needs only Xcode Command Line Tools):

```bash
git clone https://github.com/meduzkin/mywavebar.git
cd mywavebar
./build.sh                      # universal arm64+x86_64 binary + .app bundle
open MyWaveBar.app
```

Or grab `MyWaveBar.app.zip` from [Releases](https://github.com/meduzkin/mywavebar/releases), unzip and run. The bundle is ad-hoc signed (no Apple Developer ID), so Gatekeeper will block the first launch of a browser download: open it once, dismiss the warning, then System Settings → Privacy & Security → **Open Anyway** (on macOS 14 and older, right-click → Open also works). Or just clear the quarantine flag instead:

```bash
xattr -dr com.apple.quarantine MyWaveBar.app
```

Autostart: right-click the menu-bar icon → «Запускать при входе» (registers a native Login Item via `SMAppService`).

## Token

The app talks to the (unofficial) Yandex Music API with your account's OAuth token. On first launch it shows a built-in instruction: a button opens the Yandex OAuth page — confirm access, copy `access_token=…` from the address bar, paste it into the field. The token is stored in `~/.config/ymdl/token` (mode 600).

Lookup order: `$YANDEX_MUSIC_TOKEN` → `~/.config/ymdl/token` → `~/.secrets/yandex-music`.

## How it works

Pure Swift, no third-party libraries. The rotor API (`user:onyourwave` station, or `track:<id>` for track radio) supplies the queue, `download-info` + an MD5-signed URL yields a direct 320 kbps mp3 stream, AVPlayer plays it. Likes and dislikes go through the regular library endpoints. ~1400 lines in a single `main.swift`.

## Disclaimer

This project uses the unofficial Yandex Music API and is not affiliated with or endorsed by Yandex. It only **streams** music (nothing is saved to disk) and requires your own paid subscription, but it may still violate the Yandex Music terms of service — use at your own risk, for personal listening only.

## License

Apache-2.0
