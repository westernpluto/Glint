#!/usr/bin/env python3
"""Builds the AltStore source (source.json) for Glint.

Usage: altstore_source.py <Info.plist as JSON> <ipa size> <version> <build> <download url>
                          <icon url> <release notes> <previous source.json or ''> <out>

Keeps the newest 10 versions (newest first). The app's privacy usage descriptions come
from its Info.plist, as AltStore checks them against the app it installs.
"""
import json
import sys
from datetime import datetime, timezone

(info_path, size, version, build, download, icon, notes, previous, out) = sys.argv[1:10]
info = json.load(open(info_path))

privacy = {k: v for k, v in info.items() if k.startswith("NS") and k.endswith("UsageDescription")}

entry = {
    "version": version,
    "buildVersion": build,
    "date": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "localizedDescription": notes,
    "downloadURL": download,
    "size": int(size),
    "minOSVersion": info.get("MinimumOSVersion", "27.0"),
}

versions = []
if previous:
    try:
        old = json.load(open(previous))
        versions = old["apps"][0].get("versions", [])
    except Exception:
        versions = []
versions = [entry] + [v for v in versions if not (v.get("version") == version and v.get("buildVersion") == build)]
versions = versions[:10]

source = {
    "name": "Glint",
    "identifier": "com.glint.source",
    "subtitle": "YouTube and YouTube Music for iPhone Duo",
    "iconURL": icon,
    "website": "https://github.com/westernpluto/Glint",
    "tintColor": "#FF3B30",
    "apps": [{
        "name": "Glint",
        "bundleIdentifier": info.get("CFBundleIdentifier", "com.glint.Glint"),
        "developerName": "Glint",
        "subtitle": "YouTube and YouTube Music, built for iPhone Duo",
        "localizedDescription": "A native YouTube and YouTube Music player: up to 4K, sync with your "
                                "YouTube account, lyrics, Picture in Picture and background playback.",
        "iconURL": icon,
        "tintColor": "#FF3B30",
        "category": "entertainment",
        "screenshots": [],
        "versions": versions,
        "appPermissions": {"entitlements": [], "privacy": privacy},
    }],
    "news": [],
}
json.dump(source, open(out, "w"), indent=2, ensure_ascii=False)
print(f"source.json: {len(versions)} version(s), newest {version} ({build})")
