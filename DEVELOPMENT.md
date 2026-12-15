# Development

This fork is a native macOS app. Two parts:

| Part | Where | What it is |
|---|---|---|
| The app | `mac/` | SwiftUI interface with Liquid Glass, the mpv video layer, the library file |
| The engine | `crates/popcorntime-engine` | Torrents, sources, subtitles and translation behind a local HTTP door |

The app starts the engine as a child process and talks to it on 127.0.0.1.
The interface has no network or torrent code of its own.

## What you need

- macOS 26 or later, on Apple silicon
- The Command Line Tools (`xcode-select --install`); Xcode itself is not needed
- Rust (stable) with `cargo`
- Homebrew's `mpv` (the player) and `libtorrent-rasterbar` with its Python
  bindings (the torrent engine; without it the engine falls back to librqbit)

```bash
brew install mpv libtorrent-rasterbar
```

## Build

```bash
cd mac
./build.sh            # makes mac/dist/Popcorn Time.app
./build.sh --install  # also copies it to /Applications (the app must be closed)
```

`build.sh` builds the engine in release mode, builds the Swift package, puts
the engine inside the bundle and signs it ad hoc.

## Test

```bash
cd mac && swift test                # the choices, the library, the rules
cargo test --workspace              # the engine's crates
```

The app can also test itself, in the background and on scratch data, so the
real library is never touched:

```bash
cd mac
tools/autoteste.sh ui movie 8                 # the catalogue, then a film page
tools/autoteste.sh play '<magnet>' tt1727587  # a real stream through the player
```

It prints a JSON report; with `PT_SHOTS=<folder>` it also saves pictures of
the window. Do not run the `play` scenario while a film is playing in the
installed app: both would share the line and spoil each other's numbers.

## Lint and format (Rust)

```bash
cargo clippy   # see linting errors
cargo fmt      # format code
```

## The engine's door

```
popcorntime-engine --cache <dir> [--logs <dir>]
```

It prints `READY <port> <token>` and then answers `POST /rpc/<command>` on
127.0.0.1 with a JSON body and the `x-pt-token` header. It leaves when the
process that started it goes away, dropping the torrent and the stream cache.
The commands are the `match` in `crates/popcorntime-engine/src/main.rs`.

## Layout

```
mac/Sources/PopcornCore        models, engine client, source ranking, library (tested)
mac/Sources/CMpv               libmpv in an OpenGL layer (loaded at run time)
mac/Sources/PopcornTime        the interface
crates/popcorntime-engine      the door
crates/popcorntime-stream      torrents (libtorrent helper in Python, librqbit), subtitles, translation
crates/popcorntime-yts-client  catalogues and sources
tools/auditoria                measurements behind the decisions in PROJETO.md
```

The former Tauri/React app lives on in the `feat/mpv-player` branch.
