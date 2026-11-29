# ShareLAN

Share files, folders, text and clipboard between a Windows laptop and an Android phone over the same WiFi. One Flutter codebase, installed on both.

## One-time setup

1. Install Flutter (https://docs.flutter.dev/get-started/install/windows) and, for Windows desktop builds, Visual Studio with the "Desktop development with C++" workload. For Android, install Android Studio.
2. Put this folder somewhere, open a terminal inside it, and generate the platform folders (this keeps the `lib/` and `pubspec.yaml` already here):

   ```
   flutter create --platforms=windows,android --project-name sharelan .
   flutter pub get
   ```

3. **Android permissions.** Open `android/app/src/main/AndroidManifest.xml` and add these lines inside `<manifest>`, above `<application>`:

   ```xml
   <uses-permission android:name="android.permission.INTERNET"/>
   <uses-permission android:name="android.permission.ACCESS_WIFI_STATE"/>
   <uses-permission android:name="android.permission.CHANGE_WIFI_MULTICAST_STATE"/>
   ```

## Run / build

```
flutter run -d windows            # test on laptop
flutter run -d <android-device>   # test on phone (USB debugging on)

flutter build windows --release   # -> build\windows\x64\runner\Release\
flutter build apk --release       # -> build\app\outputs\flutter-apk\app-release.apk
```

Copy the APK to your phone and install it. For the laptop, zip the whole `Release` folder (the .exe needs the DLLs beside it) or wrap it with an installer tool such as Inno Setup.

## Using it

1. Connect both devices to the **same WiFi**.
2. Open ShareLAN on both. Each shows a 6-digit **PIN**.
3. The other device appears under "Nearby devices". Tap Files / Folder / Text / Clipboard.
4. Enter the **receiver's PIN** when asked (remembered until the app closes).
5. Received files go to the `ShareLAN` folder shown on the home card (Downloads\ShareLAN on Windows; the app's own folder on Android).

First launch on Windows triggers a firewall prompt: allow **Private networks**.

## What's new in v1.2

- **Stronger security.** Every connection now starts with a fresh X25519 key agreement (forward secrecy), so recorded traffic can't be decrypted later. The 6-digit PIN is now a **one-time pairing code**: you enter it once per device, the two apps swap a random 256-bit secret, and from then on they authenticate each other with that secret (no PIN, nothing to brute-force). The PIN changes after every pairing and after 5 wrong tries.
- **Resumable transfers.** If WiFi drops, the app reconnects (up to 3 times) and continues where it stopped. Interrupted partial files are kept for 7 days, so Retry also resumes. (Folders are re-zipped on a manual retry, so those restart.)
- **Share menu (Android).** Pick ShareLAN in any app's Share sheet (Gallery, Files, Chrome...), choose a nearby device, and it sends.
- **Background transfers (Android).** A foreground service keeps transfers going with the screen off or the app minimized. Turn on Settings > "Keep running in the background" to also receive while minimized.

**Important:** v1.2 is not compatible with older versions. Install v1.2 on every device.

## Sending over Bluetooth (no WiFi)

ShareLAN works over any IP network, including a **Bluetooth Personal Area Network (PAN)**. Nothing extra is installed; the app just needs the two devices to share a network.

1. Pair the phone and laptop in Bluetooth settings.
2. On the phone, turn on the hotspot and share it over Bluetooth ("Bluetooth tethering"; the menu name varies by phone).
3. On Windows: Settings > Bluetooth & devices > Devices, select the phone, next to *Personal Area Network (PAN)* click **Join**, then **Connect**.
4. Open ShareLAN on both. The address tagged **(Bluetooth)** under "Your IP" is that device's Bluetooth address. On the other device use **Add device by IP** and type it. (Auto-discovery may not see across Bluetooth, so the IP step is the reliable way.)

Notes: Bluetooth is much slower than WiFi, so it suits small files. If the laptop can't be reached, allow ShareLAN through Windows Firewall for Public networks, or set the Bluetooth network profile to Private. In-app steps are under Settings > "Use Bluetooth instead of WiFi". iPhone is not covered by this route.

## Features (v1.1)

- Accept / decline prompt before files are received, with "Always accept from this device"
- PINs are remembered per device, so you type them once
- Cancel a running transfer, and Retry a failed one
- Speed and time remaining on every transfer
- Received history that survives restarts, with Open / Show in folder / Copy
- Option to copy received text to the clipboard automatically
- Light / dark / system theme (Settings)
- Windows: drag files or folders onto the window to send them
- Android: "Save received files to Downloads" (Settings, needs "all files access")
- Optional Windows installer (`ShareLAN-Setup.exe`) built by the GitHub workflow

## iPhone (iOS)

The same code builds for iPhone. GitHub builds an **unsigned** `ShareLAN-unsigned.ipa` on a Mac runner (`flutter build ios --no-codesign`); it's attached to each release.

An unsigned IPA can't be installed directly. Pick one route:
- **Free (sideload):** sign and install it with Sideloadly or AltStore using your Apple ID. With a free Apple ID the app must be re-installed every 7 days.
- **Paid ($99/year Apple Developer Program):** sign it with your certificate and distribute through TestFlight or the App Store. This needs signing secrets added to the workflow.

iPhone notes:
- Keep ShareLAN open on the iPhone while sending or receiving. iOS pauses apps in the background.
- On first launch iOS asks for **Local Network** access. Tap Allow.
- Received files appear in the Files app > On My iPhone > ShareLAN.
- Auto-discovery may not work on iOS (Apple restricts WiFi broadcast). If the other device doesn't appear, tap **Add device by IP** and type the "Your IP" shown on the Windows app, and the other way round.

## How it works

- **Discovery:** each app broadcasts a small UDP beacon (port 45454) every 3 s and lists the beacons it hears. "Add by IP" (top right) is the fallback.
- **Transfer:** direct TCP (port 45455) between the devices, no server or internet.
- **Security:** AES-256-GCM, key derived from the receiver's PIN (PBKDF2-SHA256) plus a random per-connection salt. Every frame is authenticated and sequence-numbered. A wrong PIN fails immediately, and 5 failures per minute from one IP blocks it.
- **Folders** are zipped on the sender and arrive as a `.zip`.

## Known limits (v1)

- A 6-digit PIN protects against casual access but not a determined attacker who records your WiFi traffic and brute-forces the PIN offline. Upgrade path: a PAKE (SPAKE2) or certificate pinning.
- On Android, received files land in the app-specific folder until you choose Settings > Save received files to Downloads.
- Swiping ShareLAN away from Android's recent-apps list still stops it on most phones (the app's engine is closed with it). Minimizing or turning the screen off is fine.
- Pairing is not a formal PAKE protocol. An attacker would have to actively intercept your WiFi during the first pairing of two devices, and could then try to guess that PIN offline. Pair on a network you trust. After pairing, no PIN is used.
- Paired secrets and trusted-device ids are stored unencrypted in the app's settings file.
- iPhone: Share-menu receiving and background service are Android-only.
- Some routers use "AP/client isolation" (common on guest WiFi), which blocks device-to-device traffic. Use the main WiFi or your phone's hotspot.
- Large transfers on Android stop if the app is backgrounded for long; keep the screen on.
- Written without a Flutter SDK available, so it hasn't been compiled yet. If `flutter pub get` or `flutter run` reports an error, send it to me and I'll fix it.

## Publishing on GitHub

```
git init
git add .
git commit -m "Initial commit: ShareLAN"
git branch -M main
git remote add origin https://github.com/<your-username>/sharelan.git
git push -u origin main

git tag v1.0.0
git push origin v1.0.0     # triggers .github/workflows/build.yml
```

GitHub Actions builds the Android APK and the Windows zip and attaches both to a
release under the repo's **Releases** page. You can also run the workflow manually
from the **Actions** tab.

Note: if you haven't committed the generated `android/` and `windows/` folders, the
workflow generates them itself and adds the Android network permissions automatically.
