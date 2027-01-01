# Muffly for iPhone

Open [Muffly.xcodeproj](Muffly.xcodeproj), select **Muffly** and run on iOS 18 or later. For a physical device select your team under Signing & Capabilities. Keep signing settings local.

Muffly opens directly to Home on first launch. Tap the muffin in the top-right corner of Home to play **Muffin Armageddon**. With Reduce Motion on, tap **Play** to confirm. The animation returns to the same Home screen after 16.47 seconds.

Each replay starts with sound at your current media volume, even in Silent Mode, and mixes with other audio. Use the volume buttons to adjust media volume or tap **Mute** to silence just the intro. Tap the animation for more muffins. There’s no skip control.

To test, launch a fresh install with no arguments and check that Home opens without the intro. Tap the muffin. Check that **Mute** and **Unmute** only change the sound, while repeated taps elsewhere trigger **UNSKIPPABLE CUTSCENE** without shortening or extending playback. Relaunch and check that Home opens immediately.

## Command center

**Home** opens the signed-in account’s published screen, if any. Tap Home again to switch between that screen and Standard Home. **Apps** shows its ordered apps, unread messages and badges. **Apps → Standard Home** opens the original plan, alarm, photo picks and shortcuts when Home is customized. **More** contains secondary apps and built-in tools whose tiles have been replaced. Link-only apps open from a direct link or targeted message.

Muffly listens for changes to your apps, messages and photo choices while active. It checks again after reconnecting and when you open Home or Apps. An interactive screen runs in an isolated frame. Its host checks the published revision and permissions before forwarding actions. Saved work belongs to the account and screen ID. A photo choice goes to the importing app’s own queue and can finish after the screen goes away.

Built-in apps resume their working view. The current app's dock button returns to its commands while working. Tap it again to resume. Choosing a different explicit web command opens that destination fresh. A request arriving while a sheet is open can be opened from the strip above the dock after dismissing the sheet. Now Playing stays accessible while working elsewhere.

**Account** uses the existing iPhone Keychain session. Photos runs natively. The other tools need the matching web build at `https://apps.neckardt.com`. Their WebViews ask the native account for an access token when making requests. Only the main frame on the approved origin and the configured Supabase project qualify. A sign-out closes these views. Downloads and unsynced work stay in separate per-account WebKit stores. Cold launches of web tools require a connection.

For a simulator smoke test, use a test account. Start a task draft, switch to Habits through Apps and switch back. Verify the draft survives, then open a private site, switch to Account and sign out. Verify the next account has its own views. Try Photos → Try sample import without an account. The SwiftUI preview is in [MufflyShell](Muffly/Shell/MufflyShell.swift).

## Add a private task with Siri

Sign in to Muffly and say **“Siri, add a task to Muffly”** or **“Siri, new task in Muffly.”** Dictate the title when asked. You can also run **Shortcuts → Muffly → Add Task**. Unlock this iPhone if asked. The action needs a connection and confirms only after Tasks returns a receipt. Check **Tasks → Inbox** if the result is uncertain. Each new invocation creates a separate task. Timing words stay in the title, with no scheduled alert.

For the [Siri AI Developer Preview](https://developer.apple.com/documentation/appintents/siri-ai-developer-preview), run this same scheme with Xcode 27.3 and its iOS 27.3 SDK using development signing or internal TestFlight. The SDK condition adds [ToolIntent conformance](https://developer.apple.com/documentation/appintents/toolintent) to the same intent. Try **“Siri, add pick up batteries to my Muffly inbox”** on an Apple Intelligence device with Siri AI available in your region and iOS 27.3 or later. Mention Muffly when it's in the background. During the preview, Siri uses the tool in place of fixed shortcut phrases. The shortcut remains in Shortcuts.

## Dot and Universal Links

Tap **Dot** from Home or an app. On first use, paste your private ChatGPT Dot link in **Account → Edit profile** and save it. Clear the field to remove the shortcut. Each account has its own destination. On the website, a saved link appears in **Apps → Dot**.

Share normal HTTPS links such as `https://apps.neckardt.com/recall/`, `/tasks/`, `/audiobooks/`, `/nounly/` or `/sites/`. The iPhone opens the matching module after sign-in. An exact saved Habit set uses `/recall/?set=<uuid>`. A generic Habits link doesn't start a new set. A published app uses `/experience/?id=<slug>`. These links require sign-in and resolve to that account’s own screen. Use `/photos/review`, `/photos/activity` and `/alarm/` for native destinations. Links unsupported by the installed version open in a separate browser rather than doing nothing. Desktop and devices without the associated build use the website, which explains native-only destinations.

Pages publishes the association for `63J3699TPK.com.neckardt.Muffly`. Debug uses `MufflyLinks.entitlements` and Release uses `Muffly.entitlements`. Both include the same associated domain. After deployment, check the JSON at [the origin](https://apps.neckardt.com/.well-known/apple-app-site-association) and [Apple’s CDN](https://app-site-association.cdn-apple.com/a/v1/apps.neckardt.com).

Test from Messages or Dot on a freshly installed signed build, first cold and then while running. Check the same URL on desktop. Opening a link from Safari on the same domain can stay in Safari by design.

## iPhone stills

1. In Photos, create and pin **Muffly Inbox**. Add one group of disposable Personal Library stills. Leave the originals in place for the entire first trial.
2. Sign in, open **Apps → Photos → Choose iPhone photos** and select that group. The system picker grants only the supplied files. Leave Muffly open during copying. A complete selection resumes from its manifest. Reselect only after an incomplete handoff. Each new selection is a separate batch.
3. Check the queued count. Dot receives small previews first and requests individual full-size files (JPEG or HEIC/HEIF, up to 50 MiB each including metadata). Wi-Fi is the default. Transfers can continue in the background. Reopen after force quit or for pending saves. Allow notifications for a local alert when this phone processes the result.
4. **Review suggestions** adds an unchanged copy of the supplied still or a full-resolution 10-bit HEIC edit via add-only access. Capture date and location are carried over when provided. Look for the new items via **Photos → Library → Sort by Recently Added**. Check each copy separately. The Inbox reminder distinguishes successful writes from pending, skipped and manually verified saves. **Keep originals** hides the reminder. It never edits the source album.

The supplied still may lack original metadata, HDR, depth, Live motion or edit history. Recognizable Live Photos, video and RAW are excluded from this path. Keep Shared Library originals and paired media. Compare five separate stills with a known Camera Burst in separate selections. Count the delivered files in each. PhotoKit’s [includeAllBurstAssets](https://developer.apple.com/documentation/photos/phfetchoptions/includeallburstassets) applies to fetches and gives no guarantee about picker or Share results. Muffly cannot inspect album membership. Even equal counts cannot establish an exact match. Check each original manually before considering any deletion in Photos. Removing an item from an album leaves the library copy in place.

## Video clips

1. In **Apps → Photos → Video clips**, use **Choose from Files** for a mounted card or **Choose from Photos** for the system picker. Select up to 20 SDR H.264 or HEVC movies with at most one audio track. Choose the Sony original in `PRIVATE/M4ROOT/CLIP` or the DJI MP4/MOV. Muffly uses the supplied file, so skip Sony SUB proxies and DJI LRF sidecars.
2. Keep Muffly open and the card connected until the whole selection is copied. Each selection gets a separate local batch. An interrupted Files copy can resume by reselecting the indicated file. Reselect a missing Photos clip in a new batch. Keep your originals.
3. Review locally or tap **Ask Dot** once per batch. Check the included count and upload size. Saved, dismissed and unavailable clips are skipped. Retry failed previews before asking if you want to include them. Only timed stills and clip properties leave the device. The upload uses the photo Wi-Fi preference and can continue in the background. Reopen after force quit. You can withdraw a request or keep choosing while waiting. Late suggestions leave your choices intact.
4. **Play and trim** opens a local preview or the staged movie. Apply a suggested range, use the sliders or set the endpoints at the playhead. Play the selection, then keep one range or reset for the full clip. Keep Muffly open for export. Full clips use the supplied file. AVFoundation re-encodes trims from that file at source dimensions with the original audio track when present. HDR, log grading, stabilization and multi-track mixes are outside the trial.
5. **Keep** adds a copy using add-only Photos access. Look in **Library → Sort by Recently Added**. Check there before retrying an interrupted write. **Dismiss** frees only Muffly’s working files.

For a device check use disposable SDR clips with a visible clock and a synchronized beep, including one portrait take. Disconnect during a second copy, retry the missing file, switch accounts and reopen review. Verify the range, orientation and sound in the new Photos item. Check the originals independently.

## Camera import

1. Sign in with an existing Neckardt Apps email and password. Signing in allows private preview and finalist uploads. The phone keeps the session in Keychain. Use the account button to sign out.
2. On the Sony α7C, turn off **Ctrl w/ Smartphone** and **PC Remote**. Choose **Mass Storage** under **Setup → USB Connection**. Shoot RAW or RAW + JPEG. Use a USB-C data cable, power on the camera and unlock the iPhone.
3. If the card mounts in Files, choose **Import a folder → Browse → Locations** and select **DCIM**. Muffly remembers DCIM or a folder inside it for this account. Another folder works for one import. If the camera doesn't mount in Files, try MTP for direct discovery through ImageCaptureCore.
4. Allow camera and add-only Photos access when prompted. Keep Muffly open and the camera connected until **Safe to unplug**. Muffly verifies local copies and prepares previews. Earlier bursts can upload as copying continues. Leave room on the phone for those files and keep the card as your backup.
5. Wait for **You can switch apps**. iOS handles file uploads in the background. Dot compares previews across the import and selects frames. The server develops all shortlisted originals, including maybes. Reopen Muffly to finish if iOS pauses work or needs permission.
6. Look under **Recently Saved** in Photos for the automatic picks. Edits retain the original capture date. **Review suggestions** lets you choose the rest.

On later imports, connect the camera and open Muffly in either order. With Camera import open, Muffly checks whether the remembered folder is accessible every two seconds between copies. It scans once per detected connection. Reopening the camera or requesting a new scan can also trigger a comparison. The Camera row shows direct USB discovery or folder availability in Files. Wait for **Safe to unplug** for each new batch. Use **Reconnect folder** to renew a grant, or **? → Forget folder** to return to direct USB discovery.

Muffly remembers queued and processed RAWs across imports and restarts for each signed-in account on this iPhone. It compares SHA-256 hashes of newly copied originals, even if the name, folder or USB connection changes. Reusing a filename for different bytes creates a new shot. Comparing possible matches requires rereading their bytes from the card. An unmatched RAW of the same size may be read twice. Duplicates skip processing, uploads and saves.

**Reprocess photos** starts a separate batch for selected previous RAWs and defaults to review first. Reconnect the original card using the same USB or Files method. If a recorded hash differs or a selected file is missing, no new batch starts. Existing saves stay in Photos.

**Upgrading** keeps existing account history. Older entries without a hash still use their original source identity. Renames or switching between Files and USB can repeat those shots, and a replacement with identical metadata can be skipped. Explicitly rerunning one of these older entries records the current bytes separately and leaves the historical entry unchanged. The older on-device importer had no account owner, so choose DCIM again and start with a small folder. History stays on this installation and is lost if Muffly is deleted.

## What gets sent

The [photo API](../backend/photos/README.md) handles selection and editing. The phone groups up to 20 shots within three seconds, newest first. Undated shots stay separate. On camera cards, JPEG and HEIF companions can provide a preview for ARW and DNG originals. Standalone card JPEGs and HEIFs are skipped.

- The manifest contains an opaque job ID and ordered RAW formats. Filenames, folder paths and capture dates stay on the phone.
- The phone creates upright JPEG previews up to 1024 pixels and 2 MiB using camera thumbnails, companions or embedded previews. Camera metadata is stripped. Without a usable preview, include the matching JPEG.
- Only shortlisted RAWs upload to private storage with their metadata (up to 128 MiB per selected camera RAW, in resumable parts above 50 MiB). The server runs darktable. Dot compares the edited results together and chooses what to save, offer or reject. Editing maybes increases uploads, processing time and temporary storage. There is no local RAW development path.
- The phone downloads and checks the returned HEIC or legacy JPEG. The default auto-save policy allows Dot’s top keeper per burst at 9.0/10 or higher. You can adjust the threshold or disable auto-save. After PhotoKit confirms a save, Muffly records it locally and sends a receipt for server cleanup. Camera files stay untouched.

## Reviewing suggestions

Dot can highlight alternatives. Other suggestions appear in descending score order. Automatic saves go to Photos. Tap **Review suggestions** as soon as a finished edit appears, even if other batches are still copying or processing. Tap a thumbnail for the full edit, pinch or double-tap to zoom, and swipe between photos when zoomed out. **Keep** adds the full edit to Photos with the original capture date, even offline. **Dismiss** hides the suggestion. For directed imports, Muffly keeps its files until the server confirms the dismissal in case another screen has requested Keep. Neither action starts another edit.

The importing phone stores review files under the signed-in account. A choice made on the web stays pending until the phone confirms it. The server retains review JPEGs until that decision. Private inspection sheets are kept during curation and expire after seven days from creation once curation finishes. If a save was interrupted, check Photos and use **Already in Photos** to confirm an existing save without duplicating it.

New imports use `photo_begin_with_policy`. Earlier directed imports can still use `photo_begin_directed`. Earlier single-pick and ranked jobs finish under their original rules. Previous unedited suggestions remain marked **Preview only**. **Keep & edit** uploads that RAW only when chosen and may require reconnecting the original card.

## Progress and recovery

Muffly keeps one camera request in flight. Both USB and Files can read the next original while ImageIO prepares the last local preview, including across bursts. With a matching companion, Muffly uses an embedded preview only if it’s at least 512 pixels on the long side and 256 on the short side. Otherwise it requests a thumbnail or reads the companion. The safe-to-unplug message waits for every required preview and verified copy.

In **Photos → ? → Camera setup**, **Keep screen awake** defaults on. It applies on the visible, active Photos page during local copying and preview preparation. A covered page, a paused import, a lock or a background transition releases the request. This setting does not bypass a manual lock. A staged upload, server rendering or a review wait alone never requests the screen. If you leave during a card read, reopen Muffly and reconnect the card when prompted.

**Transfer data** separates attempted bytes from successful photo storage responses. The upload estimate covers currently planned bytes using recent confirmations to that destination. It omits editing time. It can change as originals join the queue or the service reconciles an interrupted upload. Changing networks invalidates the speed estimate. Wi-Fi and cellular settings only govern permission to transfer.

The displayed MB/s divides bytes returned by the source by time in read requests, including temporary file writes, thumbnails and companions. The camera, cable, card, iPhone and Files can all affect it. Activity shows the wall time from the start of copying to disconnect, after cataloging, alongside time spent verifying and staging, making previews, and how many extra preview bytes were read. These times overlap.

Activity shows camera discovery, file transfers, preview counts, selection, proof and export progress, saves and errors. **Copy activity report** copies the last 100 events locally and can include filenames and system messages.

Muffly keeps the ordered queue, originals and small previews in per-account app storage excluded from backup. Interrupted copies resume at the next missing file when you reconnect the same card. If a complete read was fingerprinted before a failed move, matching bytes under a new filename or connection can fill the waiting slot. Muffly verifies each finished copy against the camera size when available. Leave your originals on the card.

Muffly keeps every copied camera RAW in local storage, including frames Dot leaves out, skipped frames, rejected edits and saved picks. Storage use accumulates. A shortlist requests processing. It does not authorize disposal. The [pipeline contract](CameraPipeline.md) separates these steps and describes a test-only final selection protocol. If a write was interrupted, check Photos before using **Already in Photos**. Muffly records this manual confirmation separately.

After disconnecting, Muffly queues every burst’s missing previews in an iOS background URL session. The server continues processing received files independently. iOS decides when to run follow-up checks, transfers and Photos saves. **Pause import** pauses local work. Force quitting can cancel system transfers and prevents automatic relaunch. Open Muffly again to resume under the same account. The phone checks server status before resending files and resumes interrupted transfers at file boundaries.

**Cancel this burst** and **Cancel this edit** pause unresolved work with copied RAWs. Without a copied original, cancellation can discard the server job. **Retry** continues paused or failed work. Confirming **Skip** stops processing and records copied camera shots for future scans. Their RAWs remain on this phone. Losing a receipt reply does not repeat a recorded save. Retrying an interrupted write without checking Photos can create a duplicate.

## Test without a camera

**Try sample import** runs a simulated three-shot burst and a scripted server using bundled illustrations and a synthetic DNG. It uses no account, network or Photos writes. The simulator launch argument `-SamplePreview` opens this flow with one automatic keeper and two suggestions. Add `-SampleReview` to open the suggestion list. Use `-SampleSave` on the simulator to exercise a real PhotoKit save with the bundled sample.

Run Product → Test with an iPhone simulator selected, or from this directory run

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -project Muffly.xcodeproj -scheme Muffly -destination 'platform=iOS Simulator,name=iPhone 17e' test
```

The tests use temporary storage, synthetic credentials and mocked HTTP responses. A signed-in physical run with a Sony is still required to verify USB access, live selection, editing and the final save together.

## Audiobooks

Open Audiobooks → Book library, or choose a title directly. The native player stores downloads by signed-in account and keeps the last position and pending listening events on disk. Play downloads a regular book before starting. Previous and Next show neighboring sections. Contents opens the searchable outline. Current returns to the playing section. Auto-save defaults on for every generated book this account can access, including new audio as it arrives. Muffly auto-saves while active on Wi-Fi or wired networks by default. The website does the same while Audiobooks is visible if it can identify the network. Whole-library cellular auto-save is opt-in per account and device. During playback, even on cellular, Muffly saves existing segments covering about two hours ahead, including the file crossing that boundary. Pausing stops queuing more. This buffer does not request narration. The player still needs the current complete segment or uploaded file before starting. Playback checkpoints stay on disk every ten audio seconds on iPhone, with network sync about every 30 seconds and on pauses, seeks and backgrounding when connected. Download now uses the current connection for the current section, next two hours, or all available files. Each resumes on refresh and reports local audio bytes separately. Downloads may pause when backgrounded, offline, or out of space. Turn off auto-save to stop filling the library. Shared positions can be selected in the listening log. A seek is recorded but never advances the generation buffer by itself. Library keeps the player running. Tap Now Playing to return, or pause and resume in the library. Explicit speeds are saved per account and edition on this device. Unset titles use the average of chosen speeds rounded to 0.05×, falling back to the previous global preference or 1×.

Use Add or share a book for the existing web upload and sharing controls. Offline copies can outlive sharing until the next successful library refresh.

### CarPlay

Start a book on iPhone and open the car’s system **Now Playing** app. Muffly already publishes chapter information, play/pause and 15-second back and 30-second forward commands. The controls shown depend on the vehicle.

The CarPlay Audio capability is granted for `com.neckardt.Muffly`. The [app scene manifest](Background.plist) registers only the audiobook interface on CarPlay; the normal iPhone UI remains SwiftUI. It shares the phone’s signed-in library and player. Selecting a title starts playback. Connecting alone never starts a book. A cold start with Keychain locked shows the account as locked until protected data becomes available.

Both entitlement files request `com.apple.developer.carplay-audio` while retaining HomeKit, Associated Domains and the Release APNs configuration. The project uses [automatic signing and Xcode Cloud for managed capabilities](https://developer.apple.com/help/account/reference/provisioning-with-managed-capabilities/).

The Internal TestFlight Build [checks the signed export](ci_scripts/ci_post_xcodebuild.sh) after re-signing. Both the signature and matching App Store distribution profile must include CarPlay Audio, production APNs, HomeKit and Associated Domains. The export must contain the Audiobooks scene, its expanded `Muffly.CarPlayScene` delegate and Muffly’s Universal Link. A missing grant or profile fails the workflow. Check [Apple’s CarPlay provisioning steps](https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development) for the affected profile. Running on a development device requires a separate eligible development profile.

On Xcode 27.2 or later, [Device Hub’s CarPlay Simulator requires a physical iPhone connected by USB](https://developer.apple.com/documentation/xcode-release-notes/xcode-27_2-release-notes); the iOS Simulator alone does not validate the CarPlay dashboard. Test from the CarPlay icon in Device Hub or a parked car: Continue, a shared book, offline playback, interruptions, disconnect, reconnect and sign-out. Confirm the phone shows the same bookmark and that a second account cannot resume the first account’s audio.

## Habit practice

Open Habits → Practice now for a guided set of up to 15, or open an existing set.
Tap or swipe the answer area to reveal. The device saves the current set, face and queued
responses privately per account. Open the set online once before practicing offline.
Reconnecting retries the original events. Confirmation, undo, set aside, early review and
finish use the same learning service as the web app. A conflicting answer stays on the device.

Use the speech bubble to comment, or More → Humanify to request a wording review.
The latest 50 requests are available to that account through the existing learning summary.
A request never edits the card or its schedule. Custom sets and browsing stay in Study library.

## Notifications

Open **Apps** to read a message from Dot or mark it read. The Apps badge includes unread messages and app badges. Tapping a notification opens its target for the same account. Delivery alone leaves it unread.

**Account → Permissions & diagnostics → Enable notifications** allows alerts. On that screen, **Dot alerts and app icon badges** controls Dot delivery separately from photo alerts. If iOS has already denied permission, open notification settings there to change it.

**Test local alert** asks this iPhone to show a banner. **Test push alert** requests a private alert for this registered TestFlight installation. Requests within a minute reuse one notice. A queued request confirms only that Muffly accepted it. Keep Muffly open or tap the push to confirm receipt on the device.

Debug builds schedule local Dot alerts up to seven days ahead. Updates and cancellations take effect when the phone syncs. If Muffly is suspended, open it to fetch newer alerts.

TestFlight builds retire scheduled local Dot alerts and register this device’s preference with the server. APNs carries a generic message, badge count and notice ID. Tapping needs a connection to look up the destination in the signed-in account’s due, unread alerts. An unavailable message stays closed. A pending server update means generic alerts can still arrive. Reopen Muffly while connected to sync a mute. After offline sign-out, the phone retries removal the next time the same account signs in.

The local **Photo picks ready** alert works independently of APNs. Enable it under **Account → Permissions & diagnostics → Enable notifications**. For earlier imports the iPhone posts one alert when a batch finishes with optional edits still awaiting review. Dot decides whether to send an alert for new directed imports. Later batches can keep processing. Tap to open those suggestions under the same account. Automatic-only imports, samples, and retries of an already announced batch stay quiet. No photo or filename goes into the alert.

Muffly needs runtime on that iPhone to fetch and store the finished edits. If iOS suspends work or you force quit, you may need to reopen Muffly to finish and receive the alert.

The Release target selects `Muffly.entitlements` for push, Universal Links and HomeKit.
TestFlight requires production APNs. Open the app while connected and enable
notifications to register for Dot alerts, morning practice reminders and photo
updates. Verify the production entitlement in the signed export and test a new
alert on the iPhone. Older inbox messages stay in Apps without triggering a push.

The VPS user service in `ops/muffly-push.service` listens for new Dot alerts on
a PostgreSQL session connection. Install `python3-psycopg2` for the listener.
A once-a-minute check covers scheduled alerts and missed signals. The service starts
only with private mode-0600 `apns.p8` and `apns.json` in the existing private
`~/db-release-state` directory. Use a production APNs authentication key for
`com.neckardt.Muffly` and a JSON object with its `keyId` and `team` (Team ID).
Run `systemctl --user start muffly-push` after provisioning. Practice reminders run
once per device between 8 and 10 a.m. Pacific when practice is pending. Photo edits
coalesce between passes. No notification contains card text or image data.
