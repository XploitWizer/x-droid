# Contributing to XDroid

## Report a bug

Open an issue that includes:

- your macOS version, and the phone's model and Android version
- whether the sidebar shows the phone as **USB · File transfer** or **USB debugging**
- what you did, what you expected and what happened, with the exact error text

Phone names, serial numbers and file names can be private. Check screenshots and logs before
posting them.

## Build

You need macOS 14 or later and Xcode 15.3 or later, or its command line tools.

```sh
swift build                       # compile only
./scripts/build-app.sh            # build build/XDroid.app
./scripts/build-app.sh --install  # also install to ~/Applications and open it
```

Use the app bundle to test. The Finder service, Dock drops and icon need its `Info.plist`, so they
don't work with `swift run`. `--install` quits XDroid if it is running and replaces the installed
copy.

XDroid has no third-party package dependencies. Please raise an issue before adding one.

## How it works

`AppModel` looks for phones every two seconds and opens a `PhoneConnection` for each one that is
ready. The interface uses only that protocol, so it doesn't need to know which transport is in use.

| Transport | Used when | Implementation |
| --- | --- | --- |
| MTP | The phone is in File transfer mode | `MTPConnection` → `MTPSession` → IOUSBHost |
| adb | USB debugging is authorized (takes priority) | `ADBConnection` → `ADB` → the `adb` program |

Keep these points in mind when changing the code:

- **MTP allows one transaction at a time.** All `MTPSession` work runs on the serial queue in
  `MTPConnection`. Uploads and downloads queue each file separately, so browsing can continue
  between files.
- **MTP addresses items by numeric handle, not path.** `MTPConnection` keeps the mapping. Drop
  stale entries when an item is renamed or deleted.
- **Cancelling must leave the MTP session usable.** `abortTransfer()` sends the USB cancel request
  and waits for the phone to settle.
- **Quote every path sent to `adb shell`** with `ADB.quote`. File names are untrusted input.
- **`adb` is searched for in this order:** `ANDROID_HOME`, `ANDROID_SDK_ROOT`,
  `~/Library/Android/sdk`, Homebrew (`/opt/homebrew/bin`, then `/usr/local/bin`), then the copy
  inside the app.

### Files

| File | Purpose |
| --- | --- |
| `Sources/XDroid/XDroidApp.swift` | App entry point, Finder service, Dock drops, Settings |
| `Sources/XDroid/AppModel.swift` | Device discovery, navigation, file operations, transfers |
| `Sources/XDroid/ContentView.swift` | Window layout, sidebar, transfers panel, connection help |
| `Sources/XDroid/BrowserView.swift` | File table, toolbar, path bar, drag and drop |
| `Sources/XDroid/Models.swift` | Device, file and transfer models; dragging files out |
| `Sources/XDroid/Connection.swift` | `PhoneConnection`, `TransferReporter`, `ADBConnection` |
| `Sources/XDroid/ADB.swift` | Finds and runs `adb`, and parses its output |
| `Sources/XDroid/MTPConnection.swift` | Path-to-handle mapping; recursive upload and download |
| `Sources/XDroid/MTP.swift` | MTP protocol: sessions, listing, streaming, cancel |
| `Resources/Info.plist` | Bundle metadata, Finder service and document types |
| `scripts/build-app.sh` | Builds, signs and optionally installs the app |
| `scripts/make-icon.swift` | Draws the app icon |

## Test a change

There are no automated tests yet, so test with a real phone and use files you can afford to lose.
For a change to connections or transfers, check both transports if you can:

- connecting while the phone is locked, then unlocking it
- uploading and downloading a nested folder
- cancelling a large transfer, then browsing again
- creating, renaming and deleting a folder, including a name with spaces or an apostrophe
- unplugging the phone during a transfer

## Send a pull request

Keep each pull request to one change. Say what it does, why, and which phone and transport you
tested. Update the README if the change affects users. Contributions are released under the
project's [MIT License](LICENSE).

## Make a release

1. Update `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist`.
2. Run `./scripts/build-app.sh` and test the result.
3. Check whether `build/XDroid.app/Contents/Resources/adb` exists. The script adds it when `adb` is
   installed on your Mac. It is Google's software, not covered by XDroid's MIT License. Before
   sharing the app, either meet the terms for `adb`, including its notices, or leave it out:

   ```sh
   rm build/XDroid.app/Contents/Resources/adb
   codesign --force --deep --sign - build/XDroid.app
   ```

   Without it, File transfer mode still works. USB debugging needs `adb` on the user's Mac.
4. Zip the app:

   ```sh
   ditto -c -k --keepParent build/XDroid.app build/XDroid.zip
   ```

5. State the processor type in the release notes. `swift build` targets only the Mac it runs on;
   check with `lipo -archs build/XDroid.app/Contents/MacOS/XDroid`.

The script signs the app ad hoc. To avoid the macOS warning for people who download it, sign it
with an Apple Developer ID certificate and notarize it.
