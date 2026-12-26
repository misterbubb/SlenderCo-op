#!/bin/sh
# Builds coop_native.dll into the mod folder.
# Requires Zig (pip install ziglang) and the Lua 5.4 source code; set LUA to its folder.
set -e
cd "$(dirname "$0")"
OUT=../mod/SlenderCoop/native
mkdir -p "$OUT"
SOURCES=$(ls "$LUA"/src/*.c | grep -v -e "/lua.c" -e "/luac.c")
python3 -m ziglang cc -target x86_64-windows-gnu -O2 -shared -s -ffunction-sections -fdata-sections -Wl,--gc-sections \
    -I"$LUA/src" -I"$LUA/include" -o "$OUT/coop_native.dll" coop.c net.c $SOURCES -luser32 -lws2_32
rm -f "$OUT"/*.lib
