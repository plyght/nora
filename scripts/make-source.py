#!/usr/bin/env python3
"""Emit an AltStore/SideStore "source" feed for one Nora release.

Published as a release asset, so the stable URL
  https://github.com/<repo>/releases/latest/download/source.json
always points at the newest version.
"""
import argparse, datetime, json, os

p = argparse.ArgumentParser()
p.add_argument("--version", required=True)
p.add_argument("--build", required=True)
p.add_argument("--ipa", required=True)
p.add_argument("--repo", required=True)
p.add_argument("--tag", required=True)
a = p.parse_args()

url = f"https://github.com/{a.repo}/releases/download/{a.tag}/Nora.ipa"
source = {
    "name": "Nora",
    "identifier": "com.plyght.nora.source",
    "sourceURL": f"https://github.com/{a.repo}/releases/latest/download/source.json",
    "apps": [{
        "name": "Nora",
        "bundleIdentifier": "com.plyght.nora",
        "developerName": "plyght",
        "subtitle": "Your ring, live.",
        "localizedDescription": "A native, local-first client for your smart ring: live heart rate, sleep, recovery and activity.",
        "iconURL": f"https://raw.githubusercontent.com/{a.repo}/{a.tag}/ios/Nora/Assets.xcassets/AppIcon.appiconset/icon-1024.png",
        "versions": [{
            "version": a.version,
            "buildVersion": a.build,
            "date": datetime.date.today().isoformat(),
            "localizedDescription": f"Nora {a.version}. See https://github.com/{a.repo}/releases/tag/{a.tag}",
            "downloadURL": url,
            "size": os.path.getsize(a.ipa),
            "minOSVersion": "26.0",
        }],
        "appPermissions": {"entitlements": [], "privacy": {}},
    }],
    "news": [],
}
print(json.dumps(source, indent=2))
