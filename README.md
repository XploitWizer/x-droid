# XDroid

A native macOS app for moving files between a Mac and an Android phone over USB. It is an
alternative to Android File Transfer.

XDroid speaks **MTP**, the phone's standard "File transfer" USB mode, directly through Apple's
IOUSBHost framework. You don't need to install or enable anything on the phone, and the Mac needs
no extra drivers or libraries. If a phone already has USB debugging authorized, XDroid uses `adb`
for it instead.

<img src="docs/screenshot.png" width="800" alt="XDroid window with connected devices and places in the sidebar and the folders in a phone's internal storage in the main list">

## Features

- Finder-style browser with back/forward, a path bar, sorting and optional hidden files
- Drag files or folders from Finder into the window to copy them to the phone
- Drag items out of the window into Finder, or use **Download**
- Double-click a file to open a copy of it on the Mac
- Create folders, rename and delete on the phone
- Progress and cancel for uploads and downloads
- **Send to Android** in Finder's right-click menu
- Drop files on the XDroid Dock icon to send them to the phone
- Free-space indicator, and setup help when no phone is found

## Requirements

- macOS 14 (Sonoma) or later
- An Android phone and a USB cable that supports data
- To build from source: Xcode 15.3 or later, or its command line tools (Swift 5.10+)

## Install

### Download

**[Download the latest release](https://github.com/XploitWizer/x-droid/releases/latest)** (Macs with
Apple silicon; on an Intel Mac, build from source)

1. Under **Assets**, download the `XDroid-…-arm64.zip` file and unzip it.
2. Move XDroid to your Applications folder and open it.
3. macOS blocks it the first time because the app isn't notarized by Apple. Go to
   **System Settings → Privacy & Security** and click **Open Anyway**.

USB debugging mode needs `adb` installed on your Mac. File transfer mode needs nothing extra.

### Build from source

Clone this repository and run the build script:

```sh
git clone https://github.com/XploitWizer/x-droid.git
cd x-droid
./scripts/build-app.sh --install
```

This builds the app for your Mac's processor type, copies it to `~/Applications`, registers the
Finder service and opens XDroid. It replaces any copy already there. To build `build/XDroid.app`
without installing it, leave out `--install`.

### Uninstall

Quit XDroid and delete it from the Applications folder you put it in (`~/Applications` if you used the
build script). To remove its settings too, run
`defaults delete com.xdroid.app`.

## Connect a phone

1. Plug the phone into the Mac.
2. Unlock it. Android hides its storage while the phone is locked.
3. Tap the **Charging this device via USB** notification and choose **File transfer**.
4. If the Mac asks **Allow accessory to connect?**, click **Allow**.

XDroid finds the phone within a few seconds. To reach an SD card in File transfer mode, go up one
level (<kbd>⌘</kbd><kbd>↑</kbd>) from the phone's internal storage.

## Good to know

- **Copying replaces files with the same name without asking**, in both directions.
- **Deleting is permanent.** XDroid asks first, but there is no Trash on the phone.
- Opening a file opens a temporary copy. Changes you make to it are not saved back to the phone.
- Uploads in File transfer mode skip symbolic links and `.DS_Store` files.
- Cancelling a download in File transfer mode removes the unfinished file. Over `adb`, a cancelled
  transfer can leave a partial file behind.
- Items dragged out to Finder don't appear in the Transfers panel, so they show no progress there.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| <kbd>⌘</kbd><kbd>[</kbd> / <kbd>⌘</kbd><kbd>]</kbd> | Back / forward |
| <kbd>⌘</kbd><kbd>↑</kbd> | Enclosing folder |
| <kbd>⇧</kbd><kbd>⌘</kbd><kbd>N</kbd> | New folder |
| <kbd>⌘</kbd><kbd>⌫</kbd> | Delete selected items |
| <kbd>⌘</kbd><kbd>R</kbd> | Refresh |

## Settings

Open **XDroid → Settings** to change:

- **Send to Android**: the phone folder that receives files from Finder's menu or the Dock icon
  (default `Download`)
- **Download Folder**: where the Download button saves files on the Mac (default `Downloads`)

## Troubleshooting

**The phone doesn't appear.** Check that it is unlocked and set to **File transfer**. Then try
another cable or port, avoid USB hubs, and reconnect the phone. Also check
**System Settings → Privacy & Security → Allow accessories to connect**.

**XDroid says another app is using the phone.** Only one app can use a phone's MTP connection at a
time. Quit Android File Transfer, OpenMTP, Smart Switch, Image Capture or Photos.

**Send to Android is missing in Finder.** Turn it on in
**System Settings → Keyboard → Keyboard Shortcuts → Services → Files and Folders**.

**The phone shows "Tap Allow on your phone".** USB debugging is on but this Mac isn't authorized.
Unlock the phone and accept the prompt, or switch the phone to **File transfer**.

## Privacy

XDroid has no analytics, accounts or internet access code. Files move over the USB cable. If `adb`
is available, XDroid starts its standard background server on your Mac.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for how the code
is organized, how to test a change and how to make a release.

## License

XDroid is released under the [MIT License](LICENSE).

The license covers the code in this repository. It does not cover `adb`, which is part of Google's
Android SDK Platform-Tools and has its own terms. `adb` is not stored in this repository, but the
build script copies it into the app if it finds it on your Mac.

Android is a trademark of Google LLC. XDroid is not affiliated with or endorsed by Google.

---

Built with ❤️ by [XploitWizer](https://xploitwizer.com)
