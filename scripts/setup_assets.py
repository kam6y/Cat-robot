"""Prepare local voice assets, reusing pinned data from the main checkout when possible."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from prepare_smart_turn_assets import prepare as prepare_smart_turn
from prepare_supertonic_assets import asset_path, validate_assets

ROOT = Path(__file__).resolve().parents[1]
LOCAL = ROOT / "CaRot/LocalAssets"
RESOURCES = ROOT / "CaRot/Resources"


def reuse(source, target, files):
    if target.exists() or not source.is_dir():
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        stage = Path(tmp) / "assets"
        for entry in files:
            name = entry["path"]
            src = asset_path(source, name)
            if not src.is_file() or src.is_symlink() or src.stat().st_size != entry["size"]:
                return
            dest = asset_path(stage, name)
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, dest)
        try:
            validate_assets(stage, {"files": files})
        except ValueError:
            return  # Stale cache. Leave the destination absent for the pinned download.
        stage.rename(target)
        print("Reused", source, flush=True)


def main():
    common = subprocess.check_output(["git", "rev-parse", "--git-common-dir"], cwd=ROOT, text=True)
    main_root = (ROOT / common.strip()).resolve().parent
    dictionary = Path("JPreprocess/dictionary")
    for folder, basename in [(dictionary, "jpreprocess"), ("Supertonic", "supertonic"), ("SmartTurn", "smart-turn")]:
        manifest = RESOURCES / f"{basename}-manifest.json"
        files = json.loads(manifest.read_text())["files"]
        for app in ("CaRot", "CatRobot"):
            reuse(main_root / app / "LocalAssets" / folder, LOCAL / folder, files)

    native = LOCAL / "JPreprocess"
    args = ["--root", native, "--manifest", RESOURCES / "jpreprocess-manifest.json"]
    subprocess.run([sys.executable, ROOT / "scripts/prepare_jpreprocess_assets.py", *args], check=True)
    validate = [sys.executable, ROOT / "scripts/validate_jpreprocess_assets.py", *args]
    if not (native / "native-build.json").is_file() or subprocess.run(validate).returncode:
        print("Building the Japanese pronunciation library", flush=True)
        subprocess.run([ROOT / "scripts/build_jpreprocess.sh"], check=True)

    subprocess.run([sys.executable, ROOT / "scripts/prepare_supertonic_assets.py",
                    "--output", LOCAL / "Supertonic", "--manifest", RESOURCES / "supertonic-manifest.json"], check=True)
    smart = LOCAL / "SmartTurn"
    manifest = RESOURCES / "smart-turn-manifest.json"
    if not smart.exists():
        with tempfile.TemporaryDirectory(dir=LOCAL) as tmp:
            stage = Path(tmp) / "assets"
            prepare_smart_turn(stage, manifest, download=True)
            stage.rename(smart)
    print("Validated", prepare_smart_turn(smart, manifest), "Smart Turn / Silero files")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
