# GameNative for iOS

A SwiftUI port of GameNative's Steam library: the same screens, layout,
colors and type (Bricolage Grotesque), rebuilt natively for iPhone and iPad.
The Android app in `../app` is the reference for every screen here.

## What it does

- Steam sign-in: QR code from the Steam app, or username and password with
  Steam Guard (authenticator code, email code, or approval in the Steam app).
- Your Steam library, read over Steam's own client protocol (CM + PICS), with
  GameNative's tab bar, search, Options panel (sort, app type, layout) and
  System menu. Layouts: list, capsule, hero and carousel.
- Game pages with store screenshots and trailers, description, genres and
  review score.
- Downloads straight from Steam's CDN into
  `Documents/steamapps/common/<installdir>`, with pause, resume and cancel,
  and a Downloads & Storage screen.

## Running games

This app is the library. Starting a game is not part of it: a build that can
run games registers a `GameLauncher` (see `GameNative/Launch/GameLaunch.swift`)
at startup. Without one, Play says that this build cannot start games.

## Building

```bash
brew install xcodegen
cd ios && xcodegen
open GameNative.xcodeproj
```

The `.xcodeproj` is generated from `project.yml` and is not committed.

Debug builds accept `-demoLibrary` as a launch argument, which fills an empty
library with a few well-known games so the UI can be looked at without
signing in.

## Layout

| Folder | What is in it |
|---|---|
| `Steam/` | The Steam client: CM connection, sign-in, PICS, depot download, CDN, plus vendored Zstandard (BSD) |
| `Data/` | Library models, preferences, downloads, store details, network state |
| `UI/` | One folder per GameNative screen: Login, Library, AppScreen, Downloads, Settings |
| `Theme/` | GameNative's palette, type scale and window size classes |
| `Launch/` | The hook that hands an installed game to whatever runs it |

## License

GPL-3.0, like GameNative itself. See `../LICENSE`.
