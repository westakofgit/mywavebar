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
- **Поиск** finds artists, albums, playlists and tracks in one search. Scroll the rows horizontally. Click an album or playlist to browse its tracks or use the back arrow to return to the same search.

Click the heart next to an artist or playlist in search, in your library or on its page to save it to your Yandex Music favorites. Click again to remove the favorite. Your own playlists stay in **Плейлисты**. Removing a favorite keeps all tracks and your current queue intact.

**Shuffle** is the second button from the left in the player. Pink means on and translucent means off. Click again to restore normal order without restarting the current song. The setting persists across lists and app launches.

With shuffle on, press ▶ to start a list at random or pick a specific track to hear it first. Subsequent tracks play in random order. On radio, the player picks from the recommendations received from Yandex. Play Next takes priority. The shuffle button in a list header can enable shuffle and start that list in one click.

Click the list icon with a chevron in the lower right corner of the artwork to show or hide the queue. Hover to see the list name. The app remembers whether the queue was open.

To resize the player, open any list and drag the handle along the bottom edge. The app remembers the list height (180–620 points) across launches and temporarily limits it to the space available on your display.

## Pinned music

Artists, albums and playlists pinned in Yandex Music appear only at the top of the main **Плейлисты** page, above your playlists. Thumbnails follow your Yandex Music order from left to right and wrap onto new rows. The grid stays hidden when empty.

- Click the pin beside an artist, album or playlist title on its page. Click again to unpin. Changes are saved to Yandex Music independently of favorites.
- Hover over a thumbnail to enlarge it and see the name. Click to open its page while the current song continues. Right-click to start playback or choose **Открепить** to unpin it.
- Pins refresh when you open the player. To refresh manually, right-click a thumbnail and choose **Обновить закрепления**.

## Track shortcuts

Right-click the menu bar icon and choose **Открыть исполнителя** or **Открыть альбом** to open the current artist or album in the player while playback continues. For collaborations, choose an artist from the submenu.

Click an artist’s name to open their page or click cover art to open the album. These shortcuts work in the player and track lists. For collaborations you can select an individual artist.

Right-click a song for more actions.

- **Играть следующим** (Play next) changes the local queue. With no current track, playback starts with your selection.
- **Добавить в плейлист** (Add to playlist) lets you choose one of your Yandex Music playlists and appends the song to it. The player tells you if it is already there.
- **Открыть исполнителя** and **Открыть альбом** open the artist or album. These actions depend on the IDs supplied by Yandex Music.

## Resume playback

Starting with 0.9.0, the app restores the track, position, queue and shuffle order on launch. Press ▶ to resume. My Wave keeps the recommendations already received and your recent playback history.

Each account has a separate local file in `~/Library/Application Support/io.github.westakofgit.mywavebar/`. It stores track and queue metadata, including the query when playing search results. The app also saves playback position in preferences. The queue file excludes the OAuth token, temporary audio URLs and audio files.

## What plays next

- With shuffle off, select a track directly in search results to start a radio station based on that song after it ends. Songs queued with **Играть следующим** play before radio starts.
- With shuffle off, open an album, even from search, and select track three to hear track four next. Albums, playlists, favorites and artist track lists play to the end before radio starts from the final song.
- Shuffle plays through the shuffled queue first, including in search. Closing the menu or switching tabs keeps playback going.

To turn off autoplay, right-click the menu bar icon and uncheck **Включать похожие треки**. Search will continue with the next result and playback will stop at the end of a list. The app remembers your choice.

## Controls

- **Menu bar** shows ▶ when paused. During playback the four bars show bass, low mids, mids and treble from left to right. The player analyzes the current track locally without microphone access. Enabling Reduce Motion in macOS keeps the icon still.
- Hover over the menu bar icon for the track title and time. **Scroll** to change player volume in 5% steps, or smoothly on a trackpad. **Middle-click** to pause or resume.
- Right-click the player icon to toggle **Обложка в строке меню** (artwork) and **Название трека в строке меню** (track title) independently. Both appear to the left of the playback indicator. Artwork is on by default and the title is off. Both preferences are saved.
- **Left-click** to open the player. Artists, album and track title appear to the right of the artwork. Click an artist or album name to open its page.
- Hover over the speaker in the top right corner to reveal the volume slider. Click the speaker to mute and click again to restore the previous volume.
- The buttons below the artwork are Dislike, Shuffle, Previous, Play or Pause, Next, Track Radio and Like. Disliking a song skips it. Hover over the seek bar below the buttons to preview the time at the pointer.
- **Моя волна** to the left of the tabs starts your personal station or resumes it if paused.
- **Track radio** starts a station based on the current track. Click the radio icon next to Like, then click again to return to My Wave.
- Hover over the artwork and click **↗** to open the current song on music.yandex.ru in your browser and pause local playback. Click the artwork itself to browse the album in the player.
- **Right-click** the menu bar icon for track actions, display preferences, launch at login, token settings and Quit.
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

The player uses Swift and AVPlayer. My Wave and track radio get recommendations from the Rotor API. Library playback and search use the unofficial Yandex Music API.

## Disclaimer

This project uses the unofficial Yandex Music API and is not affiliated with or endorsed by Yandex. It only **streams** music (nothing is saved to disk) and requires your own paid subscription, but it may still violate the Yandex Music terms of service — use at your own risk, for personal listening only.

## License

Apache-2.0
