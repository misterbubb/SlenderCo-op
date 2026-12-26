"""Builds the release zip in dist/. Needs a built coop_native.dll, see native/build.sh."""

import re
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOD = ROOT / "mod" / "SlenderCoop"
SKIP = {"menu_settings.lua"}  # written by the mod at runtime, like the logs


def main():
    if not (MOD / "native" / "coop_native.dll").exists():
        sys.exit("coop_native.dll is missing, run native/build.sh first")

    version = re.search(r'core\.VERSION = "([\d.]+)"', (MOD / "Scripts" / "core.lua").read_text())[1]
    archive = ROOT / "dist" / f"SlenderCoop-{version}.zip"
    archive.parent.mkdir(exist_ok=True)

    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
        for path in sorted(MOD.rglob("*")):
            if path.is_file() and path.suffix != ".log" and path.name not in SKIP:
                z.write(path, path.relative_to(MOD.parent))
        for name in ("LICENSE", "THIRD_PARTY_LICENSES"):
            z.write(ROOT / name, f"SlenderCoop/{name}.txt")
    print(archive)


if __name__ == "__main__":
    main()
