# Contributing

Bug reports, fixes and new features are welcome. For anything bigger, please open an issue first.

## How it works

The mod runs on [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) and is mostly written in Lua. The game was built on a multiplayer shooter framework that is still in there, so the mod starts a regular Unreal listen server and teaches the single-player story to deal with several players:

- Every machine plays the story once, for its own player. Story events, items and doors are shared with messages.
- The host decides about enemies, item placement, random choices and chapter changes.
- A small native DLL hooks the few functions that Lua can't reach, and sends the game's connection through Steam.

## Layout

```
mod/SlenderCoop/        the mod, as it ends up in ue4ss/Mods
  config.lua            settings
  Scripts/
    main.lua            startup and the main loop
    core.lua            logging, settings, session state, native helper
    engine/             access to the game: hooks, events, messages between players
    session/            Steam, lobby, chapter changes, ping
    ui/                 menus and on-screen texts
    players/            bodies, flashlights, sounds, death, spectating
    enemies/            who gets hunted and who gets hurt
    story/              story sync; chapters.lua holds the data of each chapter
    dev/                state dumps and the profiler
native/                 source of coop_native.dll
installer/              the scripts that players run
tools/package.py        builds the release zip
```

If something in the story doesn't sync, start with `story/chapters.lua`. Most fixes are one line there.

## Build

The Lua files need no build step. The DLL is not in the repo, so take it from the latest release or build it. You need Python, [Zig](https://ziglang.org) and the [Lua 5.4](https://www.lua.org/ftp/) source code:

```sh
pip install ziglang
LUA=/path/to/lua-5.4 sh native/build.sh
```

To build the release zip, download `UE4SS_v4.0.0.zip` from the UE4SS releases and run:

```sh
python tools/package.py UE4SS_v4.0.0.zip
```

## Test

Run `INSTALL.cmd` from a release once, then replace `ue4ss/Mods/SlenderCoop` in the game folder (`SlenderTheArrival/Binaries/Win64`) with your version.

- Logs are in `ue4ss/Mods/SlenderCoop/logs`. Press **F8** in the game to write the current state to the log.
- Test with at least two players, and try everything as host and as client. Most bugs only show up on one side.

The addresses in `native/coop.c` belong to one specific build of the game. The mod checks them at startup and disables itself if they don't match. After a game update they have to be found again.

## Code style

- Lua is formatted with [StyLua](https://github.com/JohnnyMorganz/StyLua), C with clang-format. Both configs are in the repo.
- Calls into the game can fail at any time, so wrap them in `core.try`.
- Don't guess what the game does. Log it first.
