"""Builds the release zip.

Usage: python tools/package.py UE4SS_v4.0.0.zip

Needs a built coop_native.dll (see native/build.sh). The result is written to dist/.
"""

import re
import shutil
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOD = ROOT / "mod" / "SlenderCoop"
DIST = ROOT / "dist"

# The game runs on UE 5.3, and players don't need the UE4SS console window.
UE4SS_SETTINGS = {"MajorVersion": "5", "MinorVersion": "3", "GuiConsoleVisible": "0"}


def mod_version():
    return re.search(r'core\.VERSION = "([\d.]+)"', (MOD / "Scripts" / "core.lua").read_text())[1]


def add_ue4ss(archive, target):
    with zipfile.ZipFile(archive) as z:
        z.extractall(target)
    path = target / "ue4ss" / "UE4SS-settings.ini"
    text = path.read_bytes().decode()
    for key, value in UE4SS_SETTINGS.items():
        text, count = re.subn(rf"(?m)^{key}\s*=[^\r\n]*", f"{key} = {value}", text)
        if count != 1:
            sys.exit(f"{key} not found in UE4SS-settings.ini")
    path.write_bytes(text.encode())


def add_text(source, target):
    """Copies a text file with Windows line endings."""
    target.write_bytes(source.read_text().replace("\n", "\r\n").encode())


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    if not (MOD / "native" / "coop_native.dll").exists():
        sys.exit("coop_native.dll is missing, run native/build.sh first")

    name = f"SlenderCoop-{mod_version()}"
    out = DIST / name
    shutil.rmtree(out, ignore_errors=True)
    files = out / "files"
    files.mkdir(parents=True)

    add_ue4ss(sys.argv[1], files / "loader")
    shutil.copytree(MOD, files / "SlenderCoop", ignore=shutil.ignore_patterns("*.log", "menu_settings.lua"))
    for source in (ROOT / "installer").iterdir():
        if source.is_file():
            add_text(source, out / source.name)
    for source in (ROOT / "installer" / "files").iterdir():
        add_text(source, files / source.name)
    for text in ("LICENSE", "THIRD_PARTY_LICENSES"):
        add_text(ROOT / text, files / f"{text}.txt")

    archive = DIST / f"{name}.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
        for path in sorted(out.rglob("*")):
            z.write(path, path.relative_to(DIST))
    shutil.rmtree(out)
    print(archive)


if __name__ == "__main__":
    main()
