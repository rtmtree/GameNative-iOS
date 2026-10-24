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
