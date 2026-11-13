# StreamCap

StreamCap records your Mac screen — or a single window, or just a rectangle you draw — with your voice, your computer's sound, and, if you want one, a movable camera tile in the corner, the way streamers and tutorial makers do it. Recordings save as MP4 files you can upload anywhere. Start and stop from anywhere with ⌃⌘R, and watch the timer in your menu bar.

- **Just want to use it?** Read [Install and use](#install-and-use).
- **Want to read or change the code?** Read [For developers](#for-developers).

Requirements: macOS 14 or later.

---

# Install and use

## What you'll need to know first

StreamCap is free and the download is not signed with a paid Apple certificate, so **the first time you open it, macOS will show a security warning.** This is expected. It means the app has not paid for Apple's notarization service, not that anything is wrong with it. Steps 3 through 6 below walk you through it.

**You only do this once.** After the first launch, StreamCap opens like any other app.

## Install

1. **Download the app.** [Download StreamCap.zip](https://github.com/RavitejaKarra24/StreamCap/raw/main/StreamCap.zip). Your browser saves it to your Downloads folder.

2. **Unzip it and move it.** Double-click `StreamCap.zip` to unzip it. Drag the resulting **StreamCap** icon into your **Applications** folder.

3. **Try to open it.** Double-click **StreamCap** in Applications. A dialog appears saying macOS could not verify the app is free of malware. This is the expected warning. Click **Done**.

   > On macOS 14 (Sonoma) the wording is slightly different — "cannot be opened because Apple cannot check it for malicious software" — and the button is **OK**. The rest of the steps are the same.

4. **Open System Settings** from the Apple menu in the top-left corner of your screen, and click **Privacy & Security** in the sidebar.

5. **Scroll to the bottom** of that page, to the **Security** section. You'll see a line saying *"StreamCap" was blocked to protect your Mac.* Click **Open Anyway** next to it.

   > If **Open Anyway** isn't there, go back and try opening StreamCap once more (step 3), then return here. The button only appears for a short while after a blocked launch attempt.

6. **Confirm.** Enter your Mac password or use Touch ID, then click **Open Anyway** in the final dialog. StreamCap opens.

That's it. From now on, you open StreamCap by double-clicking it like anything else.

## Give it permission to record

The first time you record, macOS asks for permission. Click **Allow** on each prompt, or use the **Permissions** section inside StreamCap, which shows what's still needed and has an **Allow** button for each.

- **Screen & System Audio Recording** — required. Captures your display and your Mac's sound.
- **Microphone** — only needed when **Capture microphone** is on.
- **Camera** — only needed if you use the camera tile.

If you approve a permission while StreamCap is open, quit and reopen it so the change takes effect.

## Record something

1. Open **StreamCap**. Its window appears with the app icon in your Dock, and a record button appears in your menu bar.
2. Under **Mode**, pick **Screen** (screen and audio only) or **Stream + Cam** (adds the camera tile).
3. Under **Capture source**, choose **Display**, **Window**, or **Region**, then pick which one.
   - **Window** records a single window and nothing else — anything sitting on top of it stays out of the video.
   - **Region** records a rectangle you draw. Click **Select region**, drag across any screen, and let go. Press **Esc** to back out without changing anything. Your region is remembered until you draw a new one.

   Then choose your **Microphone** and, in Stream + Cam, your **Camera**.
4. Check the **Preflight** section: speak normally and confirm the meter moves. This catches a muted or wrong microphone before you record instead of after.
5. Set your **system** and **mic** levels in the audio mix. For a silent screen recording, turn both **Capture system audio** and **Capture microphone** off. This records video only, without opening the microphone or requiring microphone permission. Set a source to 0 to mute it while keeping it available for live gain changes. Audio capture switches are locked during recording.
6. In **Stream + Cam**, drag the floating camera tile wherever you want it on screen. Only the clean tile is recorded — no window edges, and none of StreamCap's own controls appear in the video.
7. Click **Start Screen Recording** (or **Start Stream Recording**). A countdown runs, then recording begins.
8. Use **Pause** / **Resume** any time, and click **Stop** when you're done.
9. Your recordings appear under **Recent recordings** in the app, where you can play, reveal, or trash them. They also live in your **Movies** folder, in the **StreamCap** folder inside it.

## Controlling a recording without switching apps

Once you start recording you are usually looking at something other than StreamCap, so you never have to come back to it:

- **⌃⌘R** starts and stops recording, and **⌃⌘P** pauses and resumes it. These work no matter which app is in front, and need no extra permission. To change them, click the shortcut under **Global shortcuts** in Options and press the combination you want (it needs ⌘ or ⌃ in it). A shortcut another app already owns is shown greyed out with a warning.
- **The menu bar item** shows a running timer while you record, and has Start/Stop, Pause, and Reveal in its menu.
- **Hide this window while recording** in Options gets the control panel out of the way automatically, and brings it back when you stop.

Quitting mid-recording finishes and saves the file first rather than throwing it away.

## Making it look edited

Turn on **Cinematic polish** and StreamCap renders a *second* file after you stop, with:

- **Auto-zoom on clicks** — the zoom eases in just before each click and back out afterwards. Nearby clicks merge into one movement instead of pumping in and out.
- **Click highlights** — a ripple where you clicked.
- **Motion blur** — softens fast movement.
- **Padding, background, rounded corners, and a drop shadow** — turn Padding up to reveal them.
- **Speed** — 1×, 1.25×, 1.5×, or 2×.

Your original recording is never touched. The polished copy is saved next to it with `.polished.mp4` on the end, so if you don't like the result you can change the settings and render again, or just delete it.

This is off by default on purpose: with it off, your file is finished the instant you stop. You have not lost the option, though — hover any recording, click **⋯**, and choose **Polish with current settings** whenever you like. The switch only decides whether that happens automatically.

To make that possible, StreamCap notes where your pointer went and when you clicked during every recording, and saves that next to it as a small `.json` file. **It needs no extra permission and never reads your keystrokes** — macOS lets any app see mouse movement, while reading the keyboard requires an Accessibility grant StreamCap does not ask for and does not want.

## Other things you can do with a recording

Hover a recording in the list and click **⋯**:

- **Trim…** — cut the dead air off either end. Drag the two handles, press **Play selection** (or Space) to check what you are keeping, and save. You get a copy ending in `.trimmed.mp4`; the original stays as it is. Tick **Also apply the current Cinematic polish settings** to do both in one pass.
- **Polish with current settings** — renders a polished copy of that recording, using whatever is set under Cinematic polish.
- **Export as GIF** — small and short by design, for pasting into a README, an issue, or a chat where an MP4 would just show a play button.
- **Add background music** — pick an audio file and StreamCap lays it under your narration, looped to fit and faded out at the end.

Each recording shows a small thumbnail, and you can **drag one straight out of the list** into Slack, Mail, a browser upload box, or a Finder folder.

## Settings are remembered

Everything you choose — mode, capture target, quality, codec, frame rate, countdown, audio levels, camera shape and size, the devices you picked, and where you dragged the camera tile — is saved and restored the next time you open StreamCap.

## Choosing quality, codec, and size

- **Capture quality** caps the long edge of the video. 1080p at 24 fps is the default and by far the lightest on your fan and battery.
- **Video codec** picks between **H.264**, which plays in essentially anything, and **HEVC**, which produces roughly half-size files but needs a reasonably recent player. If you are not sure, leave it on H.264.
- **Stop automatically when the disk is nearly full** ends the recording cleanly while there is still room to finish the file. Letting the disk fill instead is how recordings get corrupted, so leave this on unless you have a reason not to.

## Updating

Download the zip again from the link in step 1 and replace the copy in your Applications folder. Quit StreamCap first.

After an update, macOS may ask for screen, microphone, or camera permission again. That's a side effect of the app not having a paid Apple certificate — each new build looks like a slightly different app to the system. Approve the prompts again and carry on.

You will not have to repeat the **Open Anyway** steps for an app you have already opened once, unless you rename or move it.

## Uninstalling

1. Quit StreamCap from the menu bar item (closing the window leaves it running).
2. Drag **StreamCap** from your Applications folder to the Trash.
3. To also remove its permissions: **System Settings > Privacy & Security**, then look under **Screen & System Audio Recording**, **Microphone**, and **Camera**, and remove StreamCap from each list.
4. To also forget your saved settings, run `defaults delete com.streamcap.app` in Terminal.

Your recordings live in your **Movies** folder, in the **StreamCap** folder. Uninstalling does not touch them; delete that folder yourself if you want them gone.

## Privacy

StreamCap does everything on your Mac. Nothing about your screen, camera, microphone, or recordings is uploaded anywhere — the app has no accounts, no analytics, and no network features at all. It writes the MP4 files you record into your Movies folder, and your chosen settings into the app's own preferences.

## If something goes wrong

- **Nothing happens when I double-click it.** You are probably still at the security warning — go back to step 3 above and work through to step 6.
- **"Open Anyway" isn't in System Settings.** Try opening StreamCap once more, then look again. The button only appears for a short while after a blocked launch.
- **The recording has no sound from my voice.** Check the mic level isn't at 0, and check the Preflight meter moves when you talk. If it doesn't, pick a different **Microphone** in Capture source.
- **The recording has no sound from my Mac.** Check the system level isn't at 0, and that **Screen & System Audio Recording** permission is allowed.
- **It's asking for permission again after I updated.** Expected — see [Updating](#updating). Approve the prompts.
- **The camera tile doesn't show up.** Make sure Mode is **Stream + Cam**, a camera is selected, and Camera permission is allowed.
- **The audio sounds distorted.** StreamCap warns you when the combined audio is clipping. Lower the system level, the mic level, or both.
- **Recording is heavy on the fan and battery.** Native resolution and 60 fps both cost a lot. The default 1080p at 24 fps is much lighter.
- **⌃⌘R does nothing.** Another app has claimed that shortcut. Use the menu bar item or the app window instead — the hint at the bottom of the StreamCap window is only shown when the shortcuts registered successfully.
- **My region says its display is no longer connected.** The rectangle was drawn on a monitor that has since been unplugged. Click **Reselect** and draw a new one.
- **The window I want isn't in the Window list.** It has to be open and on screen. Open it, then click **Refresh** next to the list. Very small windows are filtered out.
- **My file won't open in an older app or on another device.** Set **Video codec** to H.264 and record again. HEVC files are smaller but pickier about players.
- **I closed the StreamCap window and it's gone.** It's still running — click the record icon in your menu bar and choose **Show StreamCap**, or click the Dock icon.

---

# For developers

## Build and run

```sh
# Prerequisite: Xcode Command Line Tools — xcode-select --install
git clone https://github.com/RavitejaKarra24/StreamCap.git
cd StreamCap
./install.sh
```

`install.sh` builds a release bundle, signs it with a stable per-machine identity, verifies it, installs it to `~/Applications/StreamCap.app`, and opens it. Set `STREAMCAP_INSTALL_DIR` to install and launch from a different directory. It never uses `sudo` and never changes Gatekeeper settings globally.

`scripts/install.sh` is only a backward-compatible wrapper that forwards to the root `install.sh`; it does not contain a separate installer. Use `./install.sh` for new commands.

A locally built app is never quarantined, so you will not see the security prompt that the [Install and use](#install-and-use) section describes. To see what users see, download the zip from GitHub.

## Everyday commands

```sh
# Build and validate the bundle without installing it
STREAMCAP_INSTALL=0 ./scripts/build-app.sh release
open .build/release/StreamCap.app

# Regenerate the downloadable zip at the repo root
./scripts/package-zip.sh

# Rebuild the committed app icon after changing its source
./scripts/build-icon.sh

# Plain SwiftPM build
swift build

# Run the tests — no camera, microphone, or screen-recording grant needed
swift test
```

## Distribution model

StreamCap ships as an **ad-hoc signed zip committed at the repo root**, downloadable via `https://github.com/RavitejaKarra24/StreamCap/raw/main/StreamCap.zip`. There is no Developer ID signature, no notarization, no DMG, no Homebrew cask, and no Mac App Store build — all of those require a paid Apple Developer membership. Please don't add notarization steps to the build scripts; they cannot run without credentials this project does not have.

`scripts/package-zip.sh` is the whole pipeline in one command: build, ad-hoc sign, archive with `ditto -c -k --keepParent`, unpack that archive to a temp directory, and re-verify the signature on the unpacked copy. Two details matter:

- **`ditto`, never `zip`.** The `zip` command drops symlinks and extended attributes, which invalidates the code signature. On Apple silicon that produces an app that simply won't launch, with no useful error.
- **Re-verifying the unpacked archive**, not just the staged bundle, is what catches a broken archive on your machine instead of a stranger's.

Two signing modes exist, selected with `STREAMCAP_SIGN_MODE`:

| Mode | Used by | Why |
|---|---|---|
| `local` (default) | `install.sh`, local builds | A stable per-machine identity, so macOS keeps your TCC grants across rebuilds |
| `adhoc` | `scripts/package-zip.sh` | Portable `codesign --sign -`, the only thing that makes sense on someone else's Mac |

**The committed zip is a build artifact under source control, and git will not tell you it is stale.** Regenerate and commit it in the same change as any user-facing update, and bump `CFBundleShortVersionString` in `Sources/StreamCap/Info.plist` — with no auto-updater, that string is the only way anyone can tell what they're running. CI fails if the committed zip's version doesn't match the source, but it cannot detect a code change you shipped without a version bump.

If the "Open Anyway" friction ever starts costing real users, the migration is additive: buy the membership, swap `--sign -` for a Developer ID identity, add `notarytool submit --wait` and `stapler staple`, and delete the security-warning steps from the README.

## Layout

```text
Sources/StreamCap/
  StreamCapApp.swift            App entry, menu commands, terminate handling
  ContentView.swift             Control panel UI and recording dock
  AppState.swift                Recording orchestration and UI state
  ScreenRecorder.swift          ScreenCaptureKit and AVAssetWriter pipeline
  FrameCompositor.swift         Software camera PiP compositor
  MicCapture.swift              48 kHz mic capture and level samples
  PCMRingBuffer.swift           Thread-safe audio ring buffer
  CameraManager.swift           AVCaptureSession and latest frame
  CameraOverlayWindow.swift     Draggable camera preview
  CountdownOverlayWindow.swift  Pre-recording countdown HUD
  RegionSelectionWindow.swift   Drag-to-select overlay for region capture
  NoiseSuppressor.swift         Spectral-subtraction microphone noise reduction
  CursorTrack.swift             Pointer and click sidecar recorded alongside the MP4
  ZoomPlan.swift                Turns clicks into an auto-zoom timeline (pure)
  PolishSettings.swift          What the post-recording pass should do
  PostRenderer.swift            AVAssetReader → CoreImage → AVAssetWriter polish pass
  RenderContext.swift           Shared CIContext and pixel buffer pool
  GIFExporter.swift             Animated GIF export
  TrimSheet.swift               Range picker for trimming a recording
  MusicMixer.swift              Background music via AVMutableComposition
Tests/StreamCapTests/           Coordinate, zoom, audio, and render tests
  StatusItemController.swift    Menu bar item with live timer and controls
  GlobalHotKeys.swift           Carbon hot keys for start/stop and pause
  RecordingLibrary.swift        Recent recordings listing and file actions
  Preferences.swift             Typed UserDefaults store for saved settings
  Permissions.swift             Screen, camera, and microphone permissions
  RecordingTelemetry.swift      Live level, duration, and health signals
  PreflightMicMonitor.swift     Pre-recording microphone confidence check
  Models.swift                  Capture modes, targets, quality, tile options
  Info.plist                    Bundle metadata and usage descriptions
  Resources/AppIcon.icns        Packaged macOS application icon
scripts/
  build-app.sh                  Bundle assembly, signing, installation, validation
  package-zip.sh                Builds, archives, and re-verifies the downloadable zip
  build-icon.sh                 Reproducibly renders the ICNS icon
  generate-icon.swift           Vector icon drawing source
  ensure-identity.sh            Creates the stable local signing identity
install.sh                      Build, install to ~/Applications, launch
StreamCap.zip                   The committed download (regenerate, never hand-edit)
```

## Architecture

Capture runs through ScreenCaptureKit into an `AVAssetWriter` MP4 pipeline, H.264 or HEVC. The filter is either `SCContentFilter(display:excludingWindows:)` or `SCContentFilter(desktopIndependentWindow:)` depending on the chosen target. Region capture is the display filter plus `SCStreamConfiguration.sourceRect`, not a filter kind of its own, so the same window exclusions apply. System audio arrives on the ScreenCaptureKit stream; microphone audio is captured separately at 48 kHz and mixed through a ring buffer, which is what allows independent live gain on each source. In Stream + Cam mode, camera frames are composited into the screen frames in software rather than recorded as a separate track, so the tile is baked into a single flat MP4. Pause and resume adjust presentation timestamps so the output has no timeline gaps, and StreamCap's own control windows are excluded from the capture.

Three details in that pipeline are load-bearing and easy to undo by accident:

- **Two coordinate spaces.** ScreenCaptureKit reports frames in Core Graphics' space (origin at the top-left of the *primary* display, y downward). `NSWindow.frame` and `CIImage` use AppKit's (origin bottom-left, y upward). The compositor works in AppKit space and takes the captured content's frame in that space, so `CoordinateSpace.appKitFrame(fromCoreGraphics:)` — not `SCDisplay.frame` — is what places the camera tile. Using the CG rect directly happens to work on a single-display Mac and silently misplaces the tile everywhere else. `CaptureRegion` is the same trap in a second place: it stores the drawn rect in AppKit space so the compositor can use it unconverted, and `sourceRect(displayAppKitFrame:)` flips it into the display-local, top-left space `SCStreamConfiguration.sourceRect` wants. Handing the stored rect straight to ScreenCaptureKit crops the wrong area on every display but the primary.
- **`NSWindow.windowNumber` does not always fit in a `CGWindowID`.** It is a signed `Int`, and AppKit uses out-of-range sentinels for windows the window server never assigned: `NSStatusBarWindow` reports `4294967296`, exactly one past `UInt32.max`. Building the exclusion set with a plain `CGWindowID(_:)` conversion traps at runtime and takes the whole app down mid-recording. Use `CGWindowID(exactly:)` and skip what does not convert.
- **Effects that need lookahead cannot be produced live.** A zoom has to start easing in *before* the click that motivates it, which is impossible while capturing. That is the entire reason `CursorTrack` and `PostRenderer` exist: the track records what happened, and the render pass applies effects afterwards, when the whole timeline is known. Anything of that shape belongs in `PostRenderer`, not in `FrameCompositor`.
- **The cursor track has to skip paused spans**, exactly like the recorder's presentation timestamps do. `CursorTracker` keeps its own active-time clock for this. Timestamping against wall-clock time instead makes every event after a pause land late, and the error grows with each pause.
- **The audio track must never end up empty.** `AVAssetWriter` fails `finishWriting` if an input received zero samples, which loses the entire recording. When system audio is off, a 10 ms timer writes mic audio (or silence) on a synthetic clock; when system audio is on but its callback never fires, a watchdog switches to that same clock after two seconds rather than producing a silent file.

CI (`.github/workflows/ci.yml`) validates the assembled `.app` rather than only compiling the Swift executable, packages a zip from source, and checks that the committed zip is signed, valid, and version-matched.

## Limitations

- macOS 14 or later, and the protected permissions listed above.
- No auto-updater. Updates are a manual re-download or a rebuild from source.
- Ad-hoc signatures change between builds, so users may be re-prompted for TCC permissions after an update. This is the strongest practical argument for buying a Developer ID.
- 1080p at 24 fps is the default profile; native resolution and 60 fps are available but substantially more expensive in CPU and power.
- Window capture fixes the output size when recording starts. Resizing the window mid-recording letterboxes it rather than re-encoding at a new size, and the camera tile is positioned against the window's frame as it was at that moment.
- The global shortcuts default to ⌃⌘R and ⌃⌘P and can be rebound in Options. If another app already owns a combination, StreamCap does not get it and says so rather than silently failing.
- Cinematic polish and trimming render a second file rather than editing in place, and there is **no timeline editor** — trimming keeps one continuous range, with no cuts in the middle, no undo, and no project format. A trim re-encodes the kept range rather than copying it, which is what lets the cut land on any frame instead of the nearest keyframe.
- **Speeding up drops the audio track.** Pitch-corrected time stretching is not implemented, and chipmunked narration is worse than none.
- Auto-zoom follows *clicks*, not attention. A recording where nobody clicks gets no zooms.
- Cursor smoothing and cursor resizing are not implemented. Both need `showsCursor = false` plus drawn cursor sprites, which means bundling artwork and accepting that the wrong cursor will sometimes be drawn.
- Noise reduction removes steady broadband noise (fans, hiss, room tone). It does not remove keyboard clicks, which share their spectrum with speech.
- No device frames. The background, padding, rounding, and shadow are implemented; wrapping the result in a MacBook bezel is not.
