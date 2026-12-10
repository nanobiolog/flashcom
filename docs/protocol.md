# FlashCom light protocol v2

All coding lives in `core/`. Transmit schedules and external edge streams share one format: arrays of signed microsecond durations (`+d` = light on for d µs, `-d` = off).

## Physical layer

A **chip** is one light slot of duration `T = 1 / chip_rate`. Two line codes are available:

| Code | Symbol | Chips | Notes |
|---|---|---|---|
| Manchester | 1 bit | `1 → 10`, `0 → 01` | transition in every bit → self clocking |
| PPM‑4 | 2 bits | one ON chip at position 0–3 | 25 % duty, max off run 6 chips |
| Morse | – | dot 1 · dash 3 · gap 1/3/7 | text only, no framing |

Standard chip rates are 4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50 and 60 Hz. The bit rate is `chip_rate / 2` for both binary codes.

## Frame

```
gap(6 chips OFF) | preamble 0xAAA (12 bits) | sync 0x1ACFFC (24 bits)
| header 5 B + RS(2) | body (data + CRC-16) + RS(nsym) | gap(6 chips OFF)
```

Header: `[ver:2 | flags:4 | fec_level:2]`, `sender`, `seq`, `channel`, `body_len`.

Flags: `ENC=1`, `FOUNTAIN=2`, `CALIB=4`, `ACK=8`. The FEC level selects 12, 25, 50 or 100 % Reed–Solomon parity: `nsym = level% × (data + 2)`, at least 2, and even.

v2 has about 30 % less overhead than v1: a 12-bit preamble, a 5-byte header and 10 bytes of crypto overhead. At 5–15 bit/s every bit is seconds of air time.

* **Reed–Solomon** over GF(2^8) (poly 0x11d, fcr 0) with errors-and-erasures decoding. A byte that contains an invalid line-code symbol (Manchester `00`/`11`, or PPM with ≠1 ON chip) is marked as an erasure, which costs half as much parity as an unknown error.
* CRC-16/CCITT-FALSE is checked over the data after RS correction.
* Calibration frames carry the rate (0.1 Hz units) as a 2-byte body, with `seq` = ladder index and `channel` = repeat index.

## Fountain mode (long messages, late joiners)

The payload is `len(2B) ‖ message` (encrypted first if a key is set), cut into K packets of P bytes. Packets are the values at x = 0..K-1 of a polynomial over GF(256). Packet j, sent as body `j ‖ K ‖ packet`, is that polynomial evaluated at x = j (j < 255). Any K distinct packets rebuild the message by Lagrange interpolation (an MDS code), so a transmitter can loop forever and receivers can join at any time.

## Encryption

* `key = Argon2id(passphrase, salt="flashcom-kdf-v1", 8 MiB, 3 passes)`
* `enc = BLAKE2b(key, "flashcom-enc")`, `mac = BLAKE2b(key, "flashcom-mac")`, `channel = BLAKE2b(key, "flashcom-chan")[0]` (never 0)
* payload = `nonce4 ‖ XChaCha20(enc, nonce24 = nonce4‖sender‖seq‖chan‖'F'‖0…) ‖ BLAKE2b-48(mac; sender‖seq‖chan‖nonce4‖ct)`
* The overhead is 10 bytes. The 48-bit MAC and 32-bit random nonce are deliberate trade-offs for a channel that carries a few bits per second.

## Receiver pipeline

1. **Detect.** The luma plane is max-pooled to about 320 px wide. Candidate pixels are *bright* (`max(min_level, mean+24, p99.5+8)`) **or** *flickering* (a decaying map of frame-to-frame change), so blinking senders are found even in bright scenes. Blobs over 1.5 % of the frame (street lights, the moon, lit walls) are dropped. Fragments of one light (bloom, lens flare) are merged.
2. **Track.** Greedy nearest-neighbour association. No new track is created next to an existing one, tracks that drift onto the same light are merged, and when all slots are full a flickering newcomer replaces a track that never blinked (a static lamp).
3. **Sample.** The max luma in a window around the track, every frame.
4. **Binarize.** A rolling 2.5 s min/max envelope gives a mid threshold, with hysteresis `max(10 % contrast, 2·noise)`. The gate opens only for a clean *two-level* signal: few samples in the middle band, contrast at least 4× the noise, and at least 25 % modulation depth, so saturated static lamps and pure noise are rejected. Edge times are interpolated between frames.
5. **Auto-lock.** The preamble is a steady ON/OFF alternation. Its runs give the exact chip period (any rate, not only the standard ones), the line code (Manchester runs are 2:2 chips, PPM-4 1:3), and the torch's on/off latency asymmetry. A demodulator tuned to exactly those values replays the preamble and decodes the frame. A bank of fixed-rate demodulators runs in parallel as a fallback.
6. **Demodulate.** A DPLL snaps each edge onto the chip grid, with separate bias for rising and falling edges. Timing errors stay local and never slip the frame.
7. **Frame.** Sync search on every symbol phase (≤ 1 bit error, preamble tail check), then header RS, body RS, CRC, and finally the fountain/crypto layers.
8. **Morse.** Every track also runs an adaptive Morse decoder. The unit comes from both dot/dash lengths and the intra-letter gaps, and a letter is classified only when it ends. A transmission that ends with a long pause becomes a message, unless the track carried data frames.

The transmitter can also fire ON edges early by the torch's measured turn-on delay (*Calibrate → Torch timing*).

`flashsim` models torch latency, jitter, exposure integration, noise and frame drops. CI includes a realistic slow-torch gate (45 ms on / 8 ms off ±10 ms at 30 fps, arbitrary rates).

## External device line protocol (ESP32)

```
PING                        -> PONG flashcom-esp32 <ver>
PLAY <loop> <gapMs> <runs>  -> OK ... DONE
STOP                        -> OK
RX <0|1>                    -> OK; device streams "E <runs>" (edge durations)
PIN <tx> <rx> | INV <0|1>   -> OK
```
