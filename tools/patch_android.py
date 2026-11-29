#!/usr/bin/env python3
"""Patches the generated Android project for ShareLAN.

Run from the project root after `flutter create`. Safe to run repeatedly.
  - adds permissions
  - registers the Share-menu intent filters and the foreground service
  - installs MainActivity.kt / ShareService.kt from android_native/
"""
import glob
import os
import re
import sys

MANIFEST = "android/app/src/main/AndroidManifest.xml"

PERMISSIONS = [
    "INTERNET",
    "ACCESS_WIFI_STATE",
    "CHANGE_WIFI_MULTICAST_STATE",
    "MANAGE_EXTERNAL_STORAGE",
    "FOREGROUND_SERVICE",
    "FOREGROUND_SERVICE_DATA_SYNC",
    "POST_NOTIFICATIONS",
    "WAKE_LOCK",
]

FILTERS = """            <intent-filter>
                <action android:name="android.intent.action.SEND"/>
                <category android:name="android.intent.category.DEFAULT"/>
                <data android:mimeType="*/*"/>
            </intent-filter>
            <intent-filter>
                <action android:name="android.intent.action.SEND_MULTIPLE"/>
                <category android:name="android.intent.category.DEFAULT"/>
                <data android:mimeType="*/*"/>
            </intent-filter>
"""


def main():
    if not os.path.exists(MANIFEST):
        sys.exit("AndroidManifest.xml not found - run flutter create first")
    kts = glob.glob("android/app/src/main/**/MainActivity.kt", recursive=True)
    if not kts:
        sys.exit("MainActivity.kt not found")
    kt_path = kts[0]
    with open(kt_path) as f:
        m = re.search(r"^package\s+([\w.]+)", f.read(), re.M)
    if not m:
        sys.exit("could not read package name from MainActivity.kt")
    pkg = m.group(1)

    # 1. native sources
    for name in ("MainActivity.kt", "ShareService.kt"):
        with open(f"android_native/{name}.tpl") as f:
            src = f.read().replace("__PKG__", pkg)
        with open(os.path.join(os.path.dirname(kt_path), name), "w") as f:
            f.write(src)

    # 2. manifest
    with open(MANIFEST) as f:
        x = f.read()

    add = ""
    for p in PERMISSIONS:
        if f'android.permission.{p}"' not in x:
            add += f'    <uses-permission android:name="android.permission.{p}"/>\n'
    if add:
        x = x.replace("<application", add + "    <application", 1)

    if "android.intent.action.SEND\"" not in x:
        x = x.replace("</activity>", FILTERS + "        </activity>", 1)

    if "ShareService" not in x:
        service = (
            f'        <service android:name="{pkg}.ShareService" '
            'android:exported="false" '
            'android:foregroundServiceType="dataSync"/>\n'
        )
        x = x.replace("</application>", service + "    </application>", 1)

    x = x.replace('android:launchMode="singleTop"', 'android:launchMode="singleTask"')

    with open(MANIFEST, "w") as f:
        f.write(x)
    print(f"patched for package {pkg}")


if __name__ == "__main__":
    main()
