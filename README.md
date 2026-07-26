# StreamCap

A native macOS screen recorder with independent system/microphone audio controls and a movable, streaming-style camera tile.

StreamCap is **source-distributed**: it builds and installs locally, so no paid Apple Developer account, downloaded binary, or Gatekeeper workaround is required.

## Features

| Mode | What you get |
|---|---|
| **Screen** | Full-display capture with independent system and mic levels |
| **Stream + Cam** | Screen capture plus a draggable, software-composited camera tile |

- Live system/mic dB meters, silence/clipping warnings, and preflight checks
- Configurable countdown and pause/resume without timeline gaps
- 1080p / 24 fps default profile, encoded as H.264 MP4
- Circle, rounded, or square camera tiles with resize and mirror controls
- Controls are excluded from the recorded video
- Recordings save to `~/Movies/StreamCap`

## Requirements

- macOS 14 or later
- Xcode Command Line Tools (free): `xcode-select --install`
- On first use: **Screen & System Audio Recording**, **Microphone**, and—when using Stream + Cam—**Camera** permission

StreamCap processes capture data locally and writes only the recordings you create. It does not upload screen, camera, or audio data.

## Install from source

```sh
git clone https://github.com/RavitejaKarra24/StreamCap.git
cd StreamCap
./install.sh
```

The installer builds the release app, assembles a valid bundle with its icon, signs it with a stable local identity, verifies the final bundle, installs it at `~/Applications/StreamCap.app`, and opens it. It never uses `sudo` or changes Gatekeeper globally.

If the Command Line Tools are missing, run:

```sh
xcode-select --install
```

### Why local builds instead of a downloadable app?

A downloaded macOS app needs a paid Developer ID signature and notarization for the normal Gatekeeper experience. Building from this repository creates the executable on your Mac; the installer scopes quarantine removal to that locally built app only.

## First-run permissions

When macOS prompts, allow the requested capability. You can also manage permissions in **System Settings → Privacy & Security**:

- **Screen & System Audio Recording** — captures the chosen display and system audio
- **Microphone** — records narration at the selected input level
- **Camera** — supplies the optional on-video camera tile

Permissions are associated with the installed app’s bundle identifier, location, and local signing identity. Rebuilds normally retain approvals, but a material app change can cause macOS to request permission again.

## Usage

1. Open `~/Applications/StreamCap.app`.
2. Pick **Screen** or **Stream + Cam**.
3. Select a display, microphone, and (if applicable) camera.
4. Confirm the preflight meter sees your microphone, then set system and mic levels.
5. In Stream mode, drag the camera tile to its recording position.
6. Start recording. Use the on-screen controls to pause/resume or stop.
7. Find finished MP4s in `~/Movies/StreamCap`.

## Update, launch, and uninstall

```sh
# Update from your existing checkout
git pull --ff-only
./install.sh

# Launch the stable installed copy
open "$HOME/Applications/StreamCap.app"

# Uninstall
pkill -x StreamCap 2>/dev/null || true
rm -rf "$HOME/Applications/StreamCap.app"
```

## Development

```sh
# Build, package, and validate without installing
STREAMCAP_INSTALL=0 ./scripts/build-app.sh debug
open .build/debug/StreamCap.app

# Rebuild the committed application icon, if its source changes
./scripts/build-icon.sh

# Run the package’s Swift build
swift build
```

The CI workflow packages and verifies the final `.app`, rather than only compiling the Swift executable.

### Architecture

```text
Sources/StreamCap/
  StreamCapApp.swift            App entry
  ContentView.swift             Control panel UI and recording dock
  AppState.swift                Recording orchestration and UI state
  ScreenRecorder.swift          ScreenCaptureKit and AVAssetWriter pipeline
  FrameCompositor.swift         Software camera PiP compositor
  MicCapture.swift              48 kHz mic capture and level samples
  PCMRingBuffer.swift           Thread-safe audio ring buffer
  CameraManager.swift           AVCaptureSession and latest frame
  CameraOverlayWindow.swift     Draggable camera preview
  CountdownOverlayWindow.swift  Pre-recording countdown HUD
  Permissions.swift             Screen, camera, and microphone permissions
  Resources/AppIcon.icns        Packaged macOS application icon
scripts/
  build-app.sh                  Bundle assembly, signing, installation, validation
  build-icon.sh                 Reproducibly renders the ICNS icon
  generate-icon.swift           Vector icon drawing source
```

## Limitations

- StreamCap requires macOS 14+ and the protected permissions listed above.
- Source installs must be rebuilt locally to receive updates.
- This project does not ship a notarized DMG, Homebrew Cask, or Mac App Store build.
