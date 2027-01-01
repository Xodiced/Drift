<img src="Drift/Assets.xcassets/AppIcon.appiconset/icon_128@2x.png" width="96" alt="Drift app icon">

# Drift

A native BitTorrent client for macOS 26 and later, written in SwiftUI on top of
[libtorrent](https://libtorrent.org).

![Drift's main window in dark mode: a sidebar of torrent filters beside an empty torrent list](docs/screenshot.png)

<p>
  <img src="docs/settings-general.png" width="49%" align="top" alt="General settings: download folder, queue, seeding, default app and automatic adding">
  <img src="docs/settings-speed.png" width="49%" align="top" alt="Speed settings: overall limits, slow mode, smart speed and a schedule">
  <img src="docs/settings-notifications.png" width="49%" align="top" alt="Notification settings: choose which torrent events notify you, and whether to play a sound">
  <img src="docs/settings-network.png" width="49%" align="top" alt="Network settings: port, router port opening, maximum connections, encryption and finding peers">
</p>

**Status:** early development (0.1). There is no ready-made download, so you build it in Xcode.
The engine has automated tests, but they have only been run on Linux so far, and the app itself
has no UI tests. The name, icon and `com.example.Drift` identifier are placeholders.

## Features

**Adding torrents**
- Magnet links, `.torrent` files, web addresses of `.torrent` files, and drag and drop
- Choose which files to download before you start, including for links
- Watch a folder and add new `.torrent` files automatically, optionally moving them to the Trash afterward
- Make Drift the default app for magnet links and `.torrent` files from Settings

**Managing downloads**
- Sortable list with search and filters for downloading, seeding, completed, paused and failed torrents
- Drag to change the queue order, with limits on active downloads and seeds
- Download in order, so you can open files sooner
- Stop seeding automatically at a ratio you choose
- Move a download to another folder, and it carries on from there
- Remove a torrent and keep its files, or move them to the Trash
- Inspector with files and their priorities, peers, and trackers
- Torrents and queue order are kept when you relaunch

**Speed and network**
- Overall download and upload limits
- Slow mode with its own limits, from the toolbar or ⌥⌘L
- Smart speed: slows down while other apps are using the network, and speeds up again when they stop
- A schedule that turns on slow mode or smart speed, or pauses all transfers, at the times and days you choose
- DHT, local peer discovery, automatic port mapping, and protocol encryption (prefer, require or off)

**Mac integration**
- Liquid Glass toolbar and controls
- Notifications when torrents are added, finish or fail
- Low disk space warnings
- Keeps the Mac awake while downloading, and keeps going with the window closed

## Build

You need macOS 26 or later, Xcode 26 or later, and libtorrent from MacPorts or Homebrew.

1. Install libtorrent with one of these:

   ```sh
   sudo port install libtorrent-rasterbar    # MacPorts
   brew install libtorrent-rasterbar         # Homebrew
   ```

2. Get the code and open it:

   ```sh
   git clone https://github.com/Xodiced/Drift.git
   cd Drift
   open Drift.xcodeproj
   ```

3. Press **⌘R** in Xcode.

After installing or upgrading libtorrent, choose **File > Packages > Reset Package Caches**, then
**Product > Clean Build Folder** (⇧⌘K). Xcode remembers the old location otherwise.

Closing the window doesn't quit Drift. Before running a new build, quit the old copy with **⌘Q**.

If macOS never asks to allow notifications, choose your own team under **Signing & Capabilities**
and change the bundle identifier.

### Open links in Drift

Copy the built app to your Applications folder and open that copy. Then go to
**Settings > General > Open with Drift** and click **Use Drift**. If macOS refuses for `.torrent`
files, select one in Finder, press ⌘I, choose Drift under **Open with**, and click **Change All**.

### Test the engine

```sh
cd TorrentKit
swift test
```

## How it's organized

| Path | What it is |
| --- | --- |
| `Drift/` | The SwiftUI app. New files here join the target automatically. |
| `TorrentKit/Sources/TorrentKit/` | `TorrentEngine` (actor), `TorrentStore` (observable, for SwiftUI), `FolderWatcher`, models, persistence |
| `TorrentKit/Sources/CTorrentBridge/` | C++ behind a plain C header. The only code that touches libtorrent. |
| `TorrentKit/Tests/` | Engine and logic tests |
| `Config/Info.plist` | Magnet links, `.torrent` files, local network prompt, plain `http://` downloads |

Data flows one way: libtorrent alerts → `tb_session_drain` → `TorrentEngine.events` →
`TorrentStore` → views. Commands go back down as calls on the engine.

## Worth knowing

- **`Package.swift` finds libtorrent** in MacPorts or Homebrew and copies its compile flags from
  `libtorrent-rasterbar.pc`. They have to match, or the app can crash at runtime. Set
  `LIBTORRENT_PREFIX` to use a copy of your own.
- **State** lives in `~/Library/Application Support/Drift`, with one self-contained `.fastresume` per
  torrent. Queue order is in `queue.json`, because resume files don't include it.
- **The watched folder** is checked every 2 seconds. Handled files are remembered in `watched.json`,
  so removing a torrent doesn't make it come back.
- **Speed limits** come from `SpeedSettings`, which merges the normal limits, slow mode, smart speed and the schedule.
  Peers on your local network are not limited; libtorrent leaves them out by default.
- **Smart speed** reads each process's traffic from macOS's `nettop` every 5 seconds, and only while Drift is
  transferring. Other apps count as busy above 50 KB/s together, and Drift stays slow for 30 seconds after that.
  Copying files over your local network counts too. With a VPN, the VPN app itself is left out.
- **A scheduled pause** holds the whole session, so torrents you paused yourself stay paused afterward.
- **Fetching a link's file list** connects to its peers or website, so it only happens when you ask.
- **Web addresses** may be plain `http://`, which `Info.plist` allows. Drift doesn't have your browser's
  sign-ins, so files that need one have to be downloaded in the browser.
- **Notifications** that arrive within a second of each other are merged. Torrents restored at launch
  don't trigger any.
- **The seeding limit** pauses a torrent once it reaches the ratio. Resuming it lets it seed past the limit,
  until you change the limit. Those torrents are listed in `unlimited.json`.
- **Move Files to Trash** moves the torrent's whole folder, or only its own files if you keep others in there.
- **Moving a download** never replaces files: if one with the same name is in the new folder, nothing moves.
- **Quitting** waits for files that are being moved, then up to 10 seconds for state to be saved.

## Before shipping to other people

The app currently loads libtorrent from MacPorts or Homebrew, so it runs only on Macs that have it installed.
Distribution needs a static libtorrent and OpenSSL built for the deployment target (point
`LIBTORRENT_PREFIX` at it), then the hardened runtime, a Developer ID signature and notarization.
The App Sandbox is off; turning it on also requires security-scoped bookmarks for download folders.

## License

Drift, including `TorrentKit`, is available under the [BSD 3-Clause License](LICENSE). libtorrent is a
separate project with its own license.
