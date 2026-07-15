# Mac Hand Vocoder

Native macOS prototype that uses the camera to track an open hand and the microphone to play your voice back through a live vocoder-like effect. It uses the default capture devices — on a MacBook, the built-in camera and mic.

> Status: personal prototype, built June 2026. Single-file Swift app, no third-party dependencies.

## Demo

<!-- TODO(Ian): record a short screen capture (10-20s) showing the camera preview, the skeleton overlay, and the mix changing as you open/close your hand, then embed it here. -->

## Build

```sh
./build.sh
```

The app bundle is created at:

```txt
build/Mac Hand Vocoder.app
```

The build script compiles `Sources/MacHandVocoder/main.swift` directly with `swiftc` (no Xcode project, no Swift Package Manager), copies in `Info.plist`, and ad-hoc codesigns the bundle. Targets macOS 14.0+.

## Use

1. Open `build/Mac Hand Vocoder.app`.
2. Approve the Camera permission when prompted. (The Microphone prompt appears the first time you click `Start Audio`, not at launch.)
3. Wear headphones before starting audio to avoid speaker feedback.
4. Click `Start Audio`.
5. Show an open hand to increase the vocoder mix.

If the camera preview is black and the app says `camera blocked`, click `Enable Camera`. If macOS opens System Settings, turn on Camera access for Mac Hand Vocoder, then quit and reopen the app.

You can also reset the app's camera permission prompt from Terminal:

```sh
tccutil reset Camera local.codex.MacHandVocoder
```

Hand controls:

- Open palm: more vocoder/layered voice.
- Closed hand or no hand: mostly dry voice.
- Raise/lower hand: changes carrier pitch and brightness.
- Spread fingers: widens the layered stereo movement.

The window also has a control panel (start/stop audio, enable camera, pause hand tracking, a manual mix slider, an output gain slider, and a peak level meter) plus a menu bar item with show/pause/stop/quit actions.

## How it works

Everything lives in one Swift file (`Sources/MacHandVocoder/main.swift`, ~1,500 lines) using only Apple frameworks: AppKit, AVFoundation, Vision, CoreImage, QuartzCore, and AudioToolbox.

### Hand tracking (Vision)

- An `AVCaptureSession` (preset `.medium`, preferring the front `builtInWideAngleCamera` and falling back to the system default camera) delivers frames via `AVCaptureVideoDataOutput` on a serial queue, throttled to at most 30 fps.
- Each frame is run through a `VNDetectHumanHandPoseRequest` (`maximumHandCount = 2`) via `VNImageRequestHandler`. Joints below a confidence of 0.30 are discarded.
- Each of the four non-thumb fingers is classified as folded / neutral / extended by comparing the wrist-to-tip distance against the wrist-to-PIP distance, normalized by palm scale (wrist to index MCP). The extended/folded thresholds are hand-tuned (0.14/0.10 of palm scale, slightly lower for the pinky). A hand counts as \"open\" with 3+ extended fingers and \"closed\" with 3+ folded fingers.

### Gesture-to-parameter mapping

- Openness (fraction of the four fingers extended, so quantized to quarters) drives the wet/dry mix: a closed fist maps to a near-dry 0.04; an open hand goes through a ramp that lands around 0.55 with three extended fingers and 1.0 with all four; partial poses are capped at 0.35.
- Hand height (palm center y) maps to the carrier pitch (90-370 Hz) and a `tone` parameter that sweeps the formant filters.
- Finger spread relative to palm width maps to stereo spread.
- All targets are exponentially smoothed per camera frame (coefficients 0.12-0.18) so the audio parameters glide instead of jumping, and the smoothed mix (only) is then multiplied by the manual mix slider.

### Audio pipeline (AVAudioEngine)

- A tap on `AVAudioEngine.inputNode` (buffer size 512) downmixes microphone input to mono and pushes it into a lock-guarded ring buffer (2 seconds of capacity).
- An `AVAudioSourceNode` connected to `mainMixerNode` pulls samples from the ring buffer and runs the DSP per sample, outputting stereo.
- The \"vocoder-like\" effect is written from scratch:
  - a one-pole high-pass filter and a peak envelope follower (decay 0.992/sample) on the voice input;
  - a carrier made of three sine oscillators (fundamental plus detuned ~1.5x and ~2x partials), amplitude-modulated by the voice envelope;
  - three band-pass biquad \"formant\" filters whose center frequencies (roughly 420-780 Hz, 900-1720 Hz, 1850-3450 Hz) sweep with the hand-controlled tone; coefficients are recomputed every 96 samples;
  - a modulated delay-line chorus (two taps around 16 ms and 28 ms, LFOs in the 3-8 Hz range) that provides shimmer and, via the tap difference, the stereo spread;
  - `tanh` soft clipping on the wet signal and the final output.

### UI (AppKit, fully programmatic)

- A camera preview `NSView` draws `CGImage`s produced from pixel buffers via `CIContext`, mirrored via a hard-coded compile-time flag (`mirrorCameraFeed`).
- A skeleton overlay draws the hand joints and bone chains with `NSBezierPath`, plus a halo whose size and color reflect openness (first hand cyan, second pink).
- A status overlay and control panel show the mode state machine (`starting` / `waiting` / `active` / `bypass` / `paused` / `blocked`), current mix, carrier frequency, and spread; a 24 Hz timer polls the audio peak level for the meter.
- An `NSStatusItem` menu bar item and a floating window (joins all Spaces) keep the app reachable while other apps are in front.

## Package

```sh
./package.sh
```

This creates:

```txt
dist/Mac-Hand-Vocoder.dmg
```

## Limitations

- Not a true channel vocoder: a single envelope follower drives a three-band formant filter bank, rather than per-band analysis of the voice modulating matching carrier bands. \"Vocoder-like\" is the honest term.
- Only the first detected hand controls the audio; a second hand is drawn in the overlay but ignored by the gesture controller. The thumb is not used for the open/closed classification.
- The tap-to-ring-buffer-to-source-node design adds latency, and there is no latency compensation or drift correction; if the buffer underruns, the output goes silent for those samples. It also takes locks inside the audio render callback, which is not real-time-safe practice.
- No echo cancellation: without headphones, the processed output feeds back into the microphone.
- Gesture thresholds are hand-tuned for one person's hand and a typical webcam view; detection quality depends on lighting and hand angle, and control updates only arrive at the ~30 fps camera rate.
- macOS 14+ only, and everything sits in a single `main.swift`. The app is only ad-hoc signed: a copy you build locally opens normally, but a downloaded copy (e.g. the DMG) will be blocked by Gatekeeper until you approve it in System Settings.

## Notes

This is a local ad-hoc signed prototype. If you download it instead of building it yourself, macOS will block or warn on first launch.
