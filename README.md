<p align="center"><img src="app/assets/icon/icon.png" width="128" alt="FlashCom icon"></p>

# FlashCom ⚡ — messaging with light only

FlashCom sends text between phones using **only light**. The sender blinks its flashlight, screen, or an external laser/LED. The receiver decodes the blinks with its camera, or with a photodiode. There's no cellular, Wi‑Fi, or Bluetooth link between the phones, so it works in forests, on mountains and at night. Several senders can be decoded at once, messages can be encrypted, and lost blinks are repaired with forward error correction.

> Physics check: a phone flashlight reliably switches about 10–30 times per second, so the data rate is **about 5–15 bit/s**. That's enough for short texts, coordinates and SOS, but not files. A laser/LED driven by an ESP32 with a photodiode receiver reaches kbit/s.

## Features

| | |
|---|---|
| **Modulations** | Manchester OOK (default, self‑clocking) · PPM‑4 (25 % duty, cooler LED) · Morse (human readable, decodable by any Morse app) |
| **Loss repair** | Reed–Solomon FEC with erasures (10–100 % parity) · CRC‑16 · DPLL clock recovery with on/off latency compensation |
| **Long messages / late joiners** | Fountain mode: a Reed–Solomon erasure code across packets. Any K of N packets rebuild the message, so a receiver can join mid-broadcast |
| **Multi‑sender** | Detects and tracks up to 16 point lights in the camera view and decodes each one independently. Tap a light to lock on |
| **Auto-detect** | The receiver measures the sender's exact chip rate, line code (Manchester / PPM-4) and torch latency from the preamble. Morse is recognized too. You don't need to configure the receiver |
| **Private channels** | Argon2id passphrase → XChaCha20 + BLAKE2b MAC. Keys can be shared in person by QR code. Messages from other channels show as locked |
| **Calibration** | Torch timing test (with automatic turn-on delay compensation) · optical self-test (the front camera watches the room light up while the real torch blinks) · two-phone link test at the real distance. Every test shows live progress and the time left |
| **Long range** | Telephoto lens selection, zoom, manual shutter/ISO, focus locked at infinity, OIS on and EIS off |
| **External hardware** | ESP32 over Wi‑Fi (own AP, WebSocket) or USB OTG serial: drives a laser/LED (TX) and reads a photodiode (RX). USB UVC cameras can be used as receivers where Android exposes them |
| **UI** | Minimal Material 3 dark UI, red night‑vision mode, screen-as-light mode, manual Morse key |

## Download

Grab the APK from [Releases](../../releases). `arm64-v8a` fits almost every modern phone, and `universal` runs everywhere. ESP32 firmware `.bin` files are attached to the same release.

## How to use

1. **Calibrate** (once per phone): *Calibrate → Two‑phone link test*. Phone A taps **Send ladder**, and phone B, at the real distance, taps **Listen**. Use the recommended rate on both phones.
2. **Send**: type a message and tap **Transmit**. With *Repeat* on, it loops until you stop it, so receivers can join any time.
3. **Receive**: open the *Receive* tab and aim at the light. At night, use the tele lens or zoom, a fast shutter (1/500–1/2000) and high ISO, and rest the phone on something solid.
4. **Private**: in *Settings → Private channel*, set the same passphrase on all phones, or show/scan the key QR.

Range tips: total darkness and a steady receiver matter most. A cheap magnifier or flashlight reflector in front of the LED narrows the beam and multiplies range. For kilometres, use the ESP32 + laser/LED with a photodiode behind a lens.

## Repository layout

```
core/        portable C++17 engine (codec, FEC, crypto, tracker, demodulators) + tests + flashsim
app/         Flutter app; Kotlin Camera2/torch/USB plugin; JNI + dart:ffi into core
firmware/    ESP32 firmware (laser/LED transmitter, photodiode edge receiver)
docs/        protocol.md, hardware.md
```

## Build

```bash
# core + tests + channel simulator
cmake -S core -B core/build -DCMAKE_BUILD_TYPE=Release && cmake --build core/build -j
ctest --test-dir core/build --output-on-failure
./core/build/flashsim --fps 30,60 --rates 5,10,15,20,30

# app (needs Android SDK + NDK)
cd app && flutter pub get && flutter build apk --release

# firmware
pio run -d firmware/esp32 -t upload -e esp32dev
```

CI (`.github/workflows/ci.yml`) runs all of the above on every push. Pushing a `v*` tag builds signed APKs (per ABI plus universal) and firmware, then publishes a GitHub Release (`release.yml`). Release signing uses the repository secrets `KEYSTORE_B64`, `KEYSTORE_PASSWORD`, `KEY_ALIAS` and `KEY_PASSWORD`.

## Limits and honesty

- Encryption hides the *content*. The blinking light is still visible to anyone who looks.
- Phone flashlights heat up. PPM‑4 lowers the duty cycle, and some phones throttle the torch after long use.
- Camera frame rate caps the speed: the chip rate must stay below about fps/1.6. The calibration finds the real limit.
- Lasers: never aim at people, animals, vehicles or aircraft. See [docs/hardware.md](docs/hardware.md).

## License

MIT for FlashCom code. Bundled: Monocypher (CC0/BSD‑2), doctest (MIT).
