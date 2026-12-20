# CryptCloudViewer
This repository is source code of iOS app "CryptCloudViewer"
https://itunes.apple.com/us/app/cryptcloudviewer/id1458528598

## Description
This app is iOS cloud viewer with keeping encrypted. App supports device folders and remote storages: Google Drive, Dropbox, OneDrive, pCloud, Filen.io, Drime, S3, WebDAV, SFTP and Samba. Available encryption: rclone, CarotDAV, Cryptomator and gocryptfs. This app can play media files with keeping encrypted. In addition, this app can play non-native media files (ex. mpeg2) with software decoder. You can edit your cloud storages: upload, make folder, rename, move, delete items.

In version 1.4.0, Chromecast support added. Please keep the app foreground and not lock the device while casting to Chromecast.

In version 2.0.0, rewrite for iOS26 and broken features fix. Support OS is swiched to >=iOS26. Background upload, download and cast play is available in setting menu.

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

### Prepare depencency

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

## Help
https://lithium03.info/ios/ccViewer.en.html (English)

## Support / Donate

If you find CryptCloudViewer useful, Bitcoin donations are always appreciated!

* **Lightning:** `movablebull37@walletofsatoshi.com`
* **Bitcoin (On-chain):** `bc1qxezwtsucq76g7g6he3xhu7fzvhtjat6kc239qd`
* **Bitcoin (BIP47 / PayNym):** `PM8TJiQPCXVznCx3vv1k37F1TVqBhixXFUkws9L7MaB44Yp7GqZ7sXEM5Gy8rypKfVDWTyUuiQMazmsYv3LgvQsVVWM3znSuu1MS4kR4G9YmW538iF31`

