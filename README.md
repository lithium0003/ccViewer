[日本語](README.ja.md)

# CryptCloudViewer
This repository is source code of iOS app "CryptCloudViewer"
https://itunes.apple.com/us/app/cryptcloudviewer/id1458528598

## Description
This app is iOS cloud viewer on-the-fly without saving decrypted files. App supports device folders and remote storages: Google Drive, Dropbox, OneDrive, pCloud, Filen.io, Drime, S3, WebDAV, SFTP and Samba. Available encryption: rclone, CarotDAV, Cryptomator and gocryptfs. This app can play media files with keeping encrypted. In addition, this app can play non-native media files (ex. mpeg2) with software decoder. You can edit your cloud storages: upload, make folder, rename, move, delete items.

In version 1.4.0, Chromecast support added.

In version 2.0.0, rewrite for iOS26 and broken features fix. Support OS is switched to >=iOS26. Background upload, download and cast play is available in setting menu.

## Video
[![YouTube](https://img.youtube.com/vi/BelQr_-3t7c/maxresdefault.jpg)](https://www.youtube.com/watch?v=BelQr_-3t7c)

## How to compile
if you did not set up, run these commands.

### Prepare submodules
```bash
cd ccViewer
git submodule update --init --recursive
```
```bash
cd library
./build.sh
```

### Prepare dependencies

```bash
./chromecast.sh
cd work
./clone.sh
./apply_patch.sh
./build.sh
```

### Open with Xcode and compile
1. open workspace "CryptCloudViewer.xcworkspace"
2. select scheme "CryptCloudViewer" and build

If you want to use, fix these files for your own client_id and secret.
- RemoteCloud/RemoteCloud/Secret.swift
- CryptCloudViewer/CryptCloudViewer/Secret.xcconfig
- CryptCloudViewer/CryptCloudViewer/Secret.swift

## simulator build
`make build-simulator` builds the app for the iOS Simulator from a prepared workspace. The repository native libraries (`library/install`, `ffmpeg.a`) are device-only, so this target does not build from the repository root. It syncs the current app, framework, and project sources into a prepared workspace that already holds simulator-compatible native libraries, then runs an ad-hoc signed Debug build for the host architecture.

Prerequisite: the simulator-compatible native libraries are already built into the prepared workspace. See `docs/verification/issue-1/README.md` for how that workspace was prepared. The target fails if the prepared workspace is missing.

```bash
make build-simulator
```

The workspace and derived-data paths default to `/tmp/CryptCloudViewer-issue-1-simulator` and `/tmp/CryptCloudViewer-issue-1-simulator-build`. Override them on the command line:

```bash
make build-simulator SIM_WORKSPACE=/path/to/prepared SIM_DERIVED_DATA=/path/to/derived-data
```

The sync skips `library/`, `work/`, and every `ffmpeg.a` so the prepared simulator libraries are preserved. The target builds only. It does not install or launch the app.

`make deploy-simulator` installs the built app on a running simulator and launches it. Build first, then deploy:

```bash
make build-simulator
make deploy-simulator
```

The target deploys to the booted simulator by default. To target a specific device, pass its UUID:

```bash
make deploy-simulator SIM_DEVICE=A1C21420-8B18-4944-A805-CC1FE6B46ABA
```

The target fails with an actionable error if the built app is missing, so run `make build-simulator` first. It does not rebuild. It installs the existing app, then launches it with `--terminate-running-process` to replace any running instance. It never erases or resets simulator data.

## Help
https://lithium03.info/ios/ccViewer.en.html (English)

## Support / Donate

If you find CryptCloudViewer useful, Bitcoin donations are always appreciated!

* **Lightning:** `movablebull37@walletofsatoshi.com`
* **Bitcoin (On-chain):** `bc1qxezwtsucq76g7g6he3xhu7fzvhtjat6kc239qd`
* **Bitcoin (BIP47 / PayNym):** `PM8TJiQPCXVznCx3vv1k37F1TVqBhixXFUkws9L7MaB44Yp7GqZ7sXEM5Gy8rypKfVDWTyUuiQMazmsYv3LgvQsVVWM3znSuu1MS4kR4G9YmW538iF31`

