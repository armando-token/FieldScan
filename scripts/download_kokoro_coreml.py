#!/usr/bin/env python3
"""Downloads and verifies the Apache-2.0 Kokoro-82M CoreML INT8 bundle (~92 MB)
for 100% offline Apple Neural Engine (ANE) speech synthesis on iPad Air M4 and iPhone 13 Pro Max.

Destination:
  vendor/models/kokoro_coreml/
Synced automatically into `ios/FieldScanM4/BundleResources/models/kokoro_coreml/`
by `scripts/sync_manifest.py --sync-bundle` so the app ships self-contained from second 0.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys
import urllib.request

HF_REPO = "aufklarer/Kokoro-82M-CoreML-INT8"
HF_API_TREE = f"https://huggingface.co/api/models/{HF_REPO}/tree/main?recursive=true"
HF_RESOLVE = f"https://huggingface.co/{HF_REPO}/resolve/main"

# Curated high-naturalness US English & Spanish voices (keeps bundle compact while supporting EN + ES)
INCLUDED_VOICES = {
    "voices/af_heart.json",
    "voices/af_bella.json",
    "voices/am_michael.json",
    "voices/am_adam.json",
    "voices/ef_dora.json",
    "voices/em_alex.json",
}

PROJECT_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUT_DIR = PROJECT_ROOT / "vendor" / "models" / "kokoro_coreml"


def _download_file(url: str, dest: Path, expected_size: int | None = None) -> bool:
    if dest.is_file() and (expected_size is None or dest.stat().st_size == expected_size):
        return False
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "FieldScan-Kokoro-Downloader/1.0"})
    with urllib.request.urlopen(req, timeout=120) as resp, tmp.open("wb") as out:
        while True:
            chunk = resp.read(1024 * 256)
            if not chunk:
                break
            out.write(chunk)
    tmp.replace(dest)
    return True


def download_kokoro_coreml(out_dir: Path, *, all_voices: bool = False) -> dict[str, int]:
    req = urllib.request.Request(HF_API_TREE, headers={"User-Agent": "FieldScan-Kokoro-Downloader/1.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        tree = json.loads(resp.read().decode("utf-8"))

    downloaded = 0
    skipped = 0
    total_bytes = 0

    for item in tree:
        if item.get("type") != "file":
            continue
        rel = str(item.get("path") or "")
        if not rel or rel.startswith(".") or rel == "README.md":
            continue
        if rel.startswith("voices/") and (not all_voices) and rel not in INCLUDED_VOICES:
            continue
        size = item.get("size")
        dest = out_dir / rel
        url = f"{HF_RESOLVE}/{rel}"
        did_dl = _download_file(url, dest, expected_size=size if isinstance(size, int) else None)
        if did_dl:
            downloaded += 1
            print(f"[kokoro] downloaded {rel} ({(dest.stat().st_size / 1e6):.2f} MB)", flush=True)
        else:
            skipped += 1
        total_bytes += dest.stat().st_size

    return {"downloaded": downloaded, "skipped": skipped, "total_bytes": total_bytes}


def main() -> int:
    ap = argparse.ArgumentParser(description="Download Kokoro-82M CoreML INT8 offline TTS assets")
    ap.add_argument("--out-dir", default=str(DEFAULT_OUT_DIR))
    ap.add_argument("--all-voices", action="store_true")
    args = ap.parse_args()
    out_dir = Path(args.out_dir)
    res = download_kokoro_coreml(out_dir, all_voices=args.all_voices)
    print(
        f"[kokoro] ready at {out_dir} "
        f"(downloaded={res['downloaded']}, cached={res['skipped']}, total={res['total_bytes'] / 1e6:.2f} MB)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
