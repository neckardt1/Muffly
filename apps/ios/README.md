# Muffly

Muffly is a personal SwiftUI app for iPhone. Its first tool imports camera photos, chooses a frame from each burst and saves edited JPEGs to Photos. The app opens directly into that tool. All feature code lives under [CameraImport](Muffly/CameraImport).

<img src="Docs/Connect.png" alt="USB discovery and permissions" width="240"> <img src="Docs/Folder.png" alt="Saved folder unavailable, last check and check count" width="240"> <img src="Docs/Import.png" alt="Sample preview with three picks and scoring fallback" width="240">

## Run it

Open [Muffly.xcodeproj](Muffly.xcodeproj), choose the **Muffly** scheme, and press Run. The target requires iOS 18 or later. There are no external dependencies or project generation steps.

- **iPhone** — Select your team under Signing & Capabilities. Change `com.neckardt.Muffly` if your team needs a different identifier. Connect the phone, enable Developer Mode if prompted, and run from Xcode.
- **Simulator** — The first launch simulates a camera with five exposures across three scenes. Grant add-only Photos access to exercise the real save path. Expect three JPEGs including one developed from a synthetic Bayer DNG. Check Recently Saved because the edits retain the original capture dates. Relaunch to confirm deduplication. The launch argument `-WaitForCamera` shows the disconnected state instead.
- **Try sample import** — Run the bundled examples again, on either device, as a preview. This leaves Photos and the real import history alone. The Simulator launch argument `-SamplePreview` opens this mode directly.
- **Tests** — Run Product → Test (⌘U) with an iPhone Simulator selected. The tests use a temporary database and never write to your Photos library.

If `xcode-select -p` points to Command Line Tools, set `DEVELOPER_DIR` for command-line builds in your current shell.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun simctl list devices available
xcodebuild -project Muffly.xcodeproj -scheme Muffly -destination 'platform=iOS Simulator,name=iPhone 17e' test
```

Choose an installed simulator name from the list if yours differs.

## Sony α7C

1. Turn off **Ctrl w/ Smartphone** and **PC Remote**. Under **Setup → USB Connection**, try **Mass Storage** first. The original α7C also offers **Auto** and **MTP**. [Sony USB guide](https://helpguide.sony.net/ilc/2020/v1/en/contents/TP1000115335.html)
2. Turn on the camera and connect it to an unlocked iPhone with a USB-C data cable. Open Muffly and allow external-camera access and permission to add to Photos. If the camera appears as a drive in Files, tap **Import a folder → Browse → Locations**, choose the card and select **DCIM**. This also works with a card reader. If the card is missing from Files and direct discovery stalls, try MTP. [Apple photo import guidance](https://support.apple.com/en-us/118280)
3. Look for **Auto import** after selecting DCIM. On future shoots, open Muffly and connect the card in either order. Keep the app in the foreground during transfer. The USB connection alone won't launch a closed app.

The first scan covers the selected folder and its subfolders, or the entire card when using direct discovery. Muffly starts with the newest shots and never deletes camera files. Try a small card first.

### Remembering the card

Muffly stores one [iOS folder bookmark](https://developer.apple.com/videos/play/wwdc2019/719/) on the phone when you select DCIM or a folder inside it. Choose DCIM to include new camera subfolders. Other folders are one-time imports. If you used an earlier build, select the same camera folder once after updating.

While the import screen is active and idle, Muffly checks whether the saved folder is accessible every two seconds. It scans once when the folder appears, when you reopen the app, or when you tap **Check for new shots**. Repeat scans skip reading EXIF for previously reviewed files. The saved folder takes priority over direct discovery so both routes won't import the same shots.

If the card is connected but still unavailable, choose **Reconnect folder** and select it again. iOS can revoke access, and a replacement or reformatted card may need a new grant. Use **? → Forget folder** to return to direct camera discovery without erasing history.

### Reading the import screen

- **Looking for a camera** means the USB browser is waiting for iOS to report a camera. Check the access rows. **Restart USB search** restarts discovery. A drive that appears in Files can be imported through **Import a folder**.
- **Waiting for DCIM** means Muffly is checking the folder you chose. The check count and time advance even if the folder stays missing. Access denials are shown separately. The activity log records changes in availability.
- **During an import**, the screen identifies the current operation and file when available. A RAW and JPEG pair counts as two supported files and one shot. The progress bar tracks shots reviewed. The saved count advances when Photos confirms a write.
- **No update for 20s** means the current operation hasn't reported progress. A long-running operation may still finish. Waiting for an unplugged camera does not trigger the warning.
- **Activity → View all** shows the latest 100 events in memory across retries in this app session, plus up to ten file errors from the current import. **Copy activity report** puts the details on this device’s clipboard. It can include filenames, times and system messages. No photos are copied or sent.

## What was verified

The iOS 27.3 Simulator saved three edited photos from the five bundled exposures. A repeat scan found no new shots. Vision could not start its inference engine on this Simulator, so Muffly used its fallback scorer. Vision worked on macOS.

Simulator tests cover bookmark persistence, missing and reconnected folders, automatic scanning, progress and delay reporting, failure details, cancellation, and suppressing repeat imports. These use local directories. Restoring a Files grant across physical camera reconnects and direct USB discovery still need hardware validation.

Separate checks used the public-domain Sony ILCE-7C samples 4144 and 4145 from [raw.pixls.us](https://raw.pixls.us/). Core Image developed both compressed and uncompressed 14-bit ARWs to 6000 × 4000 JPEGs on the Simulator and Mac. The ARW samples are not bundled.

## How it chooses and develops shots

- [ImageCaptureCore](https://developer.apple.com/documentation/imagecapturecore/) discovers the first local non-Apple camera and opens a read session. The importer waits for a complete catalog, pairs RAW and JPEG files by folder and filename stem, and asks for previews first. If needed it transfers a companion JPEG or the original for scoring.
- [Vision](https://developer.apple.com/videos/play/wwdc2024/10163/?time=539) scores previews locally. Muffly groups shots within three seconds of the newest frame in each group. Unknown capture dates stay separate. It discards scores below −0.5 and prefers non-utility frames, then the highest score. If Vision fails it ranks by detail and exposure and reports the fallback in the results.
- [Core Image](https://developer.apple.com/documentation/coreimage/cirawfilter) develops the selected ARW or DNG at full resolution, using camera white balance and supported lens correction. JPEG and HEIF work too. Automatic adjustments enhance the scene without cropping it. Output is an upright sRGB JPEG with selected EXIF metadata. [Apple lists the ILCE-7C as RAW-compatible.](https://support.apple.com/en-us/120534)
- [PhotoKit](https://developer.apple.com/documentation/photos/phaccesslevel/addonly) adds the edits without reading the photo library. The results screen shows previews of up to 12 picks. Temporary transfers are discarded after each burst.

## Import history and retries

A local SQLite database stores identifiers of reviewed files, including passed-over burst frames. A successful save is checkpointed before moving on. Unreadable files and failed edits can be retried. Previously saved photos stay saved if a cable is unplugged or an import is stopped.

History uses camera and file metadata, not the contents of Photos. Choosing a folder and using USB are separate sources. Switching between them, changing file metadata or reinstalling the app can result in duplicates. A crash between a Photos save and the local checkpoint can also repeat that burst. Deleting a JPEG in Photos does not reset its history in Muffly.
