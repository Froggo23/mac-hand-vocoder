# Mac Hand Vocoder

Native macOS prototype that uses the built-in camera to track an open hand and the built-in microphone to play your voice back through a live vocoder-like effect.

## Build

```sh
./build.sh
```

The app bundle is created at:

```txt
build/Mac Hand Vocoder.app
```

## Use

1. Open `build/Mac Hand Vocoder.app`.
2. Approve Camera and Microphone permissions.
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

## Package

```sh
./package.sh
```

This creates:

```txt
dist/Mac-Hand-Vocoder.dmg
```

## Notes

This is a local ad-hoc signed prototype. macOS may show a security prompt the first time you open it.
