# StreamCap

Native macOS screen recorder with **adjustable system + mic audio** and a **streaming-style movable camera tile**.

Built with **SwiftUI + ScreenCaptureKit + AVFoundation** — the right stack for Mac screen/system-audio capture (same approach family as your other Mac utilities).

## Features

| Mode | What you get |
|------|----------------|
| **Screen** | Full display capture + independent system/mic levels |
| **Stream + Cam** | Same, plus a floating camera tile you can drag anywhere |

- Independent **System audio** and **Microphone** gain sliders (live while recording)
- Live dB meters, silence/clipping warnings, and preflight checks for sources and disk space
- Configurable start countdown, sticky recording controls, and pause/resume without timeline gaps
- 1080p / 24 fps default capture profile that balances quality, CPU use, and temperature
- Camera tile shapes: **Circle / Rounded / Square**, resizable, mirror toggle
- Control UI excluded from the recording; camera is **software-composited** as a clean tile
- Hardware-friendly **H.264** MP4 output via `AVAssetWriter`
- Saves to `~/Movies/StreamCap`

## Requirements

- macOS **14+**
- Permissions (granted **once** to the installed app):
  - **Screen & System Audio Recording**
  - **Microphone**
  - **Camera** (Stream + Cam mode)

## Install & run

```sh
./scripts/install.sh
open ~/Applications/StreamCap.app
```

Or:

```sh
./scripts/build-app.sh          # release build + install to ~/Applications
open ~/Applications/StreamCap.app
```

**Always launch `~/Applications/StreamCap.app`**, not a copy under `.build/`.

### Why permissions used to reset every rebuild

macOS binds Camera / Mic / Screen grants to the app’s **code signature**.  
Signing with ad-hoc (`codesign -s -`) creates a **new identity every build**, so TCC treats it as a new app and prompts again.

This project now:

1. Creates a stable local cert: **StreamCap Local Code Signing**  
   (`~/Library/Application Support/StreamCap Development Signing/`)
2. Signs every build with that same identity (not ad-hoc)
3. Installs/updates **`~/Applications/StreamCap.app`** in place (same path + bundle id)

After the first grant on the installed app, rebuilds should **keep** permissions.

If you previously granted permissions only to a `.build/.../StreamCap.app` copy, those won’t transfer — grant once more on `~/Applications/StreamCap.app`, then they stick.

Debug-only (no install):

```sh
STREAMCAP_INSTALL=0 ./scripts/build-app.sh debug
open .build/debug/StreamCap.app
```

## Usage

1. Pick **Screen** or **Stream + Cam**.
2. Allow permissions when asked (**once** on the installed app).
3. Choose display / mic / camera.
4. Speak into the selected mic and confirm the preflight meter detects a signal.
5. Set system + mic levels.
6. In Stream mode, drag the floating tile where you want it.
7. Click **Start**.
8. Use the on-screen **Pause/Resume** and **Stop** controls when needed; paused time is removed from the output.
9. Recordings land in `~/Movies/StreamCap`.

## Architecture

```
Sources/StreamCap/
  StreamCapApp.swift          App entry
  ContentView.swift           Control panel UI + sticky recording dock
  AppState.swift              Orchestration, countdown, pause state
  ScreenRecorder.swift        ScreenCaptureKit + AVAssetWriter + audio mix
  FrameCompositor.swift       Software camera PiP into frames
  MicCapture.swift            Mic → 48 kHz mono ring buffer + level samples
  PreflightMicMonitor.swift   Idle microphone confidence monitor
  PCMRingBuffer.swift         Thread-safe float ring
  CameraManager.swift         AVCaptureSession + latest frame
  CameraOverlayWindow.swift   Floating preview / positioner
  CountdownOverlayWindow.swift Pre-recording countdown HUD
  Permissions.swift           Screen / cam / mic
  Models.swift                Shared types
```

## Notes

- System audio: ScreenCaptureKit (`capturesAudio`).
- Mic is resampled to 48 kHz and mixed on a steady clock with your gain settings.
- Rebuild workflow: `./scripts/build-app.sh` then `open ~/Applications/StreamCap.app`.
