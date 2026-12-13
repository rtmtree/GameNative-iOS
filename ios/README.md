# GameNative for iOS

A SwiftUI port of GameNative's game library: the same screens, layout,
colors and type (Bricolage Grotesque), rebuilt natively for iPhone and iPad.
The Android app in `../app` is the reference for every screen here.

## What it does

- Steam sign-in: QR code from the Steam app, or username and password with
  Steam Guard (authenticator code, email code, or approval in the Steam app).
- GOG, Epic Games and Amazon Games sign-in through each store's own web
  sign-in page, as GameNative does it.
- Custom games: add a folder from Files and it appears under Local, with its
  own cover art if the folder has `cover`, `coverv` or `coverh` images.
- One library across every store, with GameNative's tab bar (All, Favorites,
  one tab per store, Local), search, Options panel (sort, app type, layout)
  and System menu. Layouts: list, capsule, hero and carousel.
- Game pages with store art, screenshots and trailers, description, genres,
  review score and, for Steam, achievements.
- Downloads from every store's CDN into `Documents/`, with pause, resume,
  cancel, verify and uninstall, and a Downloads & Storage screen.
- Game controller support: D-pad focus through the library, bumpers to change
  tab, and the button hints bar on wider screens.
- GameNative's translations, imported from the Android string resources.

## Running games

This app is the library. Starting a game is not part of it: a build that can
run games registers a `GameLauncher` (see `GameNative/Launch/GameLaunch.swift`)
at startup. Without one, Play says that this build cannot start games.

## GameNative32

The `GameNative32` target is this library with the Hangover 32-bit engine behind Play
(hangover-RTM's `gamenative32.md`). It runs 32-bit Windows games only.

- **Files in GameNative's layout.** Each game gets a container in Application Support,
  `containers/<id>/.wine/drive_c`, laid out as Android GameNative's: the engine writes the
  profile (`users/xuser/AppData/...`, `Documents`, `Saved Games`), `ProgramData` and Steam's
  `userdata` there itself (`HG32_DRIVE_C`). The game stays in its install folder.
- **Steam.** Before a Steam game: its ownership ticket, achievements and stats a previous
  session did not send, the achievement schema and the account's unlocks for the engine, and
  cloud saves down (a conflict asks which to keep). While it runs: "now playing", and a banner
  per unlock. After it: unlocks, stats and cloud saves up. What could not be sent offline is
  sent next time. The code is in `GameNative32/Steam/`.
- **Player.** VNHub's "Hybrid" by default: the engine as wasm in a web view for the CPU
  (the one place iOS lets an App Store app JIT), its GL calls drawn natively
  (`GameNative32/Web/`). `-gn32Engine native` switches to the native engine in the app's
  process (`GameNative32/Engine/`). Both write the same container.
- **Controls.** Android GameNative's on-screen controller (Winlator's input controls, profile
  0, with its icons, in `GameNative32/InputControls/`), shown when no game controller is
  connected. It is the engine's XInput pad; for a game that never asks XInput for one, the
  buttons send the keys a keyboard player would press. A tap on the picture clicks there, two
  fingers right-click; the soft keyboard and hardware keyboards type.
- **Stores.** `hideGOG`, `hideEpic` and `hideAmazon` are on: only Steam and custom games show
  (`-hideGOG NO` and so on bring a store back). Steam lists 32-bit games only, a filter that
  shows as locked.
- **Compatibility tab.** The library's last tab lists how games run on this engine, from
  `pc-32bit.json` in [RTM-WIN/compatibility-list](https://github.com/RTM-WIN/compatibility-list)
  (fetched from GitHub's `main`, so an edit merged there shows without an app update; the
  last copy is kept for offline). Chips filter by status, the library's search filters by
  title, and an entry that is in the library (Steam by app id, a custom game by title) opens
  its game page. `-compatListURL <url>` reads another file. The code is
  `GameNative/Data/Compatibility.swift` and `GameNative/UI/Library/CompatibilityPane.swift`;
  the plain GameNative target does not show the tab.

Build it after vendoring the engine (the xcframework, Wine's core, and the wasm engine with
its page):

```bash
scripts/vendor-hangover.sh      # HANGOVER=/path/to/hangover-RTM, default ../../hangover-RTM-merged
xcodegen
```

`-gn32WebDebug 1` shows the Hybrid page's status line and sends its log to the console.

For a TestFlight or App Store build, build the engine with `make xcframework-appstore` (no
JIT probe, as VNHub ships it) before vendoring.

`-gn32SelfTest` (debug builds) checks the Steam code that needs no account and prints
`[selftest]` lines.

## Building

```bash
brew install xcodegen
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
cd ios
scripts/build-gndownload.sh
xcodegen
open GameNative.xcodeproj
```

`scripts/build-gndownload.sh` builds GameNative's Rust downloader
(`../app/src/main/cpp/gn-download`) for iOS through the small C wrapper in
`gn-download-ffi/`, and writes `Vendor/GNDownload.xcframework`. GOG, Epic and
Amazon downloads go through it. Run it again whenever the Rust code changes.

The `.xcodeproj` is generated from `project.yml` and is not committed.

After changing `GameNative/Resources/en.lproj/Localizable.strings`, run
`scripts/import-translations.py` to refresh the other languages from the
Android `values-*/strings.xml` files.

Launch arguments that help when looking at the UI:

| Argument | What it does |
|---|---|
| `-demoLibrary` | Fills an empty Steam library with a few well-known games, so the UI can be looked at without signing in |
| `-library_tab <tab>` | Opens on a tab: `all`, `favorites`, `steam`, `gog`, `epic`, `amazon`, `local` |
| `-library_layout <layout>` | `list`, `gridCapsule`, `gridHero` or `carousel` |
| `-controllerScript "right,down,a"` | Debug builds only: plays controller presses, one a second, without a controller attached |

## Layout

| Folder | What is in it |
|---|---|
| `Steam/` | The Steam client: CM connection, sign-in, PICS, depot download, CDN, achievements, plus vendored Zstandard (BSD) |
| `Stores/` | One store per file (Steam, GOG, Epic, Amazon, custom games) behind a common `GameStore`, and the bridge to the Rust downloader |
| `Data/` | Library models, preferences, downloads, store details, network state |
| `UI/` | One folder per GameNative screen: Login, Library, AppScreen, Downloads, Settings |
| `Theme/` | GameNative's palette, type scale and window size classes |
| `Launch/` | The hook that hands an installed game to whatever runs it |

## License

GPL-3.0, like GameNative itself. See `../LICENSE`.
