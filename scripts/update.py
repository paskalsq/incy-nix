#!/usr/bin/env python3
"""Check INCY-DEV/incy-platforms for a newer desktop-v* release and update sources.json."""

import base64
import hashlib
import json
import os
import sys
import urllib.request
from pathlib import Path

REPO = "INCY-DEV/incy-platforms"
RELEASES_URL = f"https://api.github.com/repos/{REPO}/releases?per_page=25"
SOURCES_PATH = Path(__file__).resolve().parent.parent / "sources.json"

ARCH_MAP = {
    "x86_64-linux": ("incy-linux-x64.pkg.tar.zst", "x64"),
    "aarch64-linux": ("incy-linux-arm64.pkg.tar.zst", "arm64"),
}


def github_headers() -> dict[str, str]:
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "incy-nix-updater",
    }
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return headers


def fetch_json(url: str):
    req = urllib.request.Request(url, headers=github_headers())
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def hex_to_sri(hex_digest: str) -> str:
    raw = bytes.fromhex(hex_digest.strip())
    if len(raw) != 32:
        raise ValueError(f"Expected 32-byte SHA256 digest, got {len(raw)} bytes")
    return "sha256-" + base64.b64encode(raw).decode("ascii")


def compute_url_sri(url: str) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": "incy-nix-updater"})
    h = hashlib.sha256()
    with urllib.request.urlopen(req, timeout=180) as resp:
        while True:
            chunk = resp.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return "sha256-" + base64.b64encode(h.digest()).decode("ascii")


def asset_sri(asset: dict) -> str:
    digest = asset.get("digest") or ""
    if digest.startswith("sha256:"):
        return hex_to_sri(digest.removeprefix("sha256:"))
    return compute_url_sri(asset["browser_download_url"])


def parse_version(tag: str) -> tuple[int, ...]:
    ver = tag.removeprefix("desktop-v")
    parts = []
    for p in ver.split("."):
        try:
            parts.append(int(p))
        except ValueError:
            parts.append(0)
    return tuple(parts)


def write_github_output(values: dict[str, str]) -> None:
    out_path = os.environ.get("GITHUB_OUTPUT")
    if not out_path:
        return
    with open(out_path, "a", encoding="utf-8") as f:
        for k, v in values.items():
            f.write(f"{k}={v}\n")


def main() -> int:
    current = json.loads(SOURCES_PATH.read_text(encoding="utf-8"))
    current_version = current["version"]

    releases = fetch_json(RELEASES_URL)
    candidates = []
    for rel in releases:
        if rel.get("draft") or rel.get("prerelease"):
            continue
        tag = rel.get("tag_name") or ""
        if not tag.startswith("desktop-v"):
            continue
        assets_by_name = {a["name"]: a for a in rel.get("assets", [])}
        if all(fname in assets_by_name for fname, _ in ARCH_MAP.values()):
            candidates.append((parse_version(tag), tag, assets_by_name))

    if not candidates:
        print("No valid desktop-v* release with Linux x64 and arm64 assets found.", file=sys.stderr)
        return 1

    candidates.sort(key=lambda item: item[0], reverse=True)
    latest_tuple, latest_tag, assets_by_name = candidates[0]
    latest_version = latest_tag.removeprefix("desktop-v")

    if latest_version == current_version or latest_tuple <= parse_version(current_version):
        print(f"Already up to date at v{current_version} (latest upstream: v{latest_version}).")
        write_github_output(
            {
                "updated": "false",
                "old_version": current_version,
                "new_version": latest_version,
            }
        )
        return 0

    print(f"Updating INCY: v{current_version} -> v{latest_version}")
    new_sources = {}
    for system, (asset_name, skiko_arch) in ARCH_MAP.items():
        asset = assets_by_name[asset_name]
        sri = asset_sri(asset)
        new_sources[system] = {
            "url": asset["browser_download_url"],
            "hash": sri,
            "skikoArch": skiko_arch,
        }
        print(f"  {system}: {asset['browser_download_url']} ({sri})")

    updated_manifest = {
        "version": latest_version,
        "sources": new_sources,
    }
    SOURCES_PATH.write_text(json.dumps(updated_manifest, indent=2) + "\n", encoding="utf-8")

    write_github_output(
        {
            "updated": "true",
            "old_version": current_version,
            "new_version": latest_version,
        }
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
