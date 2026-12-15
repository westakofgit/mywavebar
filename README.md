<p align="center"><img src="assets/icon-1024.png" width="128" alt="MyWaveBar icon"></p>

# MyWaveBar Yandex Music

[Download for macOS · Apple Silicon and Intel](https://github.com/westakofgit/mywavebar/releases/latest/download/MyWaveBar-Yandex-Music.app.zip) · [Releases](https://github.com/westakofgit/mywavebar/releases)

An unofficial Yandex Music player for the macOS menu bar. This fork of [MyWaveBar by meduzkin](https://github.com/meduzkin/mywavebar) was called MyWaveBar Library before version 0.7.0. You can install it alongside the original.

🇷🇺 [Русская версия](README.ru.md)

## Library and search

Click the menu bar icon and choose a tab below the playback controls. Click the selected tab again to collapse the list.

- **Любимые** loads your liked tracks in library order, one batch at a time.
- **Исполнители** lists your favorite artists. Choose **Слушать все песни** to play all songs or **Все треки** to browse. Albums appear newest first. Click ▶ to play an album or click its cover to browse the track list.
- **Плейлисты** opens your own and saved playlists. Select a playlist, then click any track to start playing.
- **Поиск** searches for artists and tracks together. Scroll horizontally through the artists. The arrow next to an artist’s name takes you back to the same search.

Shuffle in a list header starts playback with a random track. Shuffle next to the like and dislike buttons changes the queue order without interrupting playback. Additional pages are mixed into the unplayed part of the queue.

Click the list name and chevron below the current song to show or hide the queue. The app remembers this preference.

## Track shortcuts

Click an artist’s name to open their page or click cover art to open the album. These shortcuts work in the player and track lists. For collaborations you can select an individual artist.

Right-click a song for more actions.

- **Играть следующим** (Play next) changes the local queue. With no current track, playback starts with your selection.
- **Добавить в плейлист** (Add to playlist) lets you choose one of your Yandex Music playlists and appends the song to it. The player tells you if it is already there.
- **Открыть исполнителя** and **Открыть альбом** open the artist or album. These actions depend on the IDs supplied by Yandex Music.

## Resume playback

Starting with 0.9.0, the app restores the track, position, queue and shuffle order on launch. Press ▶ to resume. My Wave keeps the recommendations already received and your recent playback history.

Each account has a separate local file in `~/Library/Application Support/io.github.westakofgit.mywavebar/`. It stores track and queue metadata, including the query when playing search results. The app also saves playback position in preferences. The queue file excludes the OAuth token, temporary audio URLs and audio files.

Playback continues in order when you close the menu or browse another tab. The player stops at the end of the list. To resume recommendations, right-click the menu bar icon and choose **Запустить Мою волну**.

## Controls

- **Menu bar**: play state icon + elapsed time (compact by default; track title optional via right-click menu).
- **Left click** — dark popover: blurred cover-art background, artwork, seekable progress bar, prev / play / next, like ❤️ / dislike 👎 (dislike also skips), volume.
- **Track radio** — the radio button starts a wave seeded by the current track («слушать похожее»); press it again to reset the filter and return to your regular My Wave.
- **Full browser mode** — the ↗ button (and a menu item) opens the current track's page on music.yandex.ru in your default browser, pausing local playback so the two don't overlap.
- **Pin button** — detaches the popover into a floating always-on-top desktop widget (position is remembered; closing it re-docks to the menu bar).
- **Right click** — menu: restart wave, pin/unpin, tray display mode, launch at login, change token, quit.
- **System Now Playing integration** — media keys, AirPods controls and the Control Center widget all work.
- The player sends radio feedback only while playing a station.
- **Updates** come from this fork's GitHub releases. The player looks for updates every six hours and offers them in the right-click menu.

UI language is Russian (so is the target audience of Yandex Music).

## Install

Requires macOS 13+ and an active Yandex Plus subscription.

1. [Download the ZIP](https://github.com/westakofgit/mywavebar/releases/latest/download/MyWaveBar-Yandex-Music.app.zip) and unzip it.
2. Move **MyWaveBar Yandex Music.app** to Applications and open it. Look for its icon in the menu bar.
3. If prompted, follow the sign-in instructions in the player. You can close the browser tab after authorization.

The app has an ad-hoc signature without an Apple Developer ID. macOS may block the first launch. If you trust the source, use **Open Anyway** under System Settings → Privacy & Security.

Build from source (needs only Xcode Command Line Tools):

```bash
git clone https://github.com/westakofgit/mywavebar.git
cd mywavebar
./build.sh                      # universal arm64+x86_64 binary + .app bundle
open "MyWaveBar Yandex Music.app"
```

Autostart: right-click the menu-bar icon → «Запускать при входе» (registers a native Login Item via `SMAppService`).

## Token

Use your own Yandex Music OAuth token. Paste it only into the app. MyWaveBar Yandex Music saves it in `~/.config/ymdl/token` (mode 600). The original MyWaveBar and ymdl share this file, so changing the saved token also affects those apps.

Lookup order: `$YANDEX_MUSIC_TOKEN` → `~/.config/ymdl/token` → `~/.secrets/yandex-music`.

## How it works

The player uses Swift and AVPlayer. My Wave gets its queue from the Rotor API. Library playback and search use the unofficial Yandex Music API and keep the order of the selected list.

## Disclaimer

This project uses the unofficial Yandex Music API and is not affiliated with or endorsed by Yandex. It only **streams** music (nothing is saved to disk) and requires your own paid subscription, but it may still violate the Yandex Music terms of service — use at your own risk, for personal listening only.

## License

Apache-2.0
