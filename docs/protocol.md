# FlashCom light protocol v1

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
gap(6 chips OFF) | preamble 0xAAAA (16 bits) | sync 0x1ACFFC (24 bits)
| header 8 B + RS(4) | body (data + CRC‑16) + RS(nsym) | gap(6 chips OFF)
```

Header bytes: `ver(3b)|flags(5b)`, `sender`, `seq`, `channel`, `body_len`, `nsym`, `frag_idx`, `frag_k`.

Flags: `ENC=1`, `FOUNTAIN=2`, `CALIB=4`, `ACK=8`.

* **Reed–Solomon** over GF(2^8) (poly 0x11d, fcr 0) with errors‑and‑erasures decoding. A byte that contains an invalid line‑code symbol (Manchester `00`/`11`, or PPM with ≠1 ON chip) is marked as an erasure. An erasure costs half as much parity as an unknown error.
* `nsym` = `fec_percent` × (data + 2), at least 2 and even.
* CRC‑16/CCITT‑FALSE runs over the data after RS correction.

## Fountain mode (long messages, late joiners)

The payload is `len(2B) ‖ message` (encrypted first if a key is set). It is cut into K packets of P bytes. Packets are the values at x = 0..K‑1 of a polynomial over GF(256), and packet j is that polynomial evaluated at x = j (j < 255). Any K distinct packets give the message back by Lagrange interpolation (an MDS code), so a transmitter can loop forever and receivers join at any time.

## Encryption

* `key = Argon2id(passphrase, salt="flashcom-kdf-v1", 8 MiB, 3 passes)`
* `enc = BLAKE2b(key, "flashcom-enc")`, `mac = BLAKE2b(key, "flashcom-mac")`, `channel = BLAKE2b(key, "flashcom-chan")[0]` (never 0)
* payload = `nonce6 ‖ XChaCha20(enc, nonce24 = nonce6‖sender‖seq‖chan‖'F'‖0…) ‖ BLAKE2b‑64(mac; sender‖seq‖chan‖nonce6‖ct)`
* Overhead is 14 bytes. The 8‑byte MAC is a deliberate trade‑off for the very slow channel.

## Receiver pipeline

1. **Detect:** max‑pool the luma plane to about 320 px wide. The threshold is `max(min_level, mean+24, p99.5+8)`. 8‑connected blobs larger than `max_blob_area` (street lights, moon) are dropped.
2. **Track:** greedy nearest‑neighbour association within `track_radius`. A track survives OFF periods and is dropped after `lost_ms` without light.
3. **Sample:** max luma in a (2r+1)² window at the track position, every frame.
4. **Binarize:** a rolling 2.5 s min/max envelope sets a mid threshold. Hysteresis is `max(10 % contrast, 2·noise)`, and the track is gated until `contrast > 5.5·noise`. Edge times are interpolated between frames, which recovers sub‑frame timing when exposure integration is partial.
5. **Demodulate:** for every candidate rate ≤ fps/1.6, a DPLL snaps each edge onto the chip grid. Rising and falling edges get separate bias estimates, because a torch turns on slower than it turns off. Errors stay local and never slip the frame.
6. **Frame:** sync search on every symbol phase (≤ 1 bit error, preamble tail check), then header RS, body RS, CRC, then the fountain/crypto layers.

The `flashsim` tool models torch latency and jitter, exposure integration, noise and frame drops. CI fails if decoding success drops below the gate.

## External device line protocol (ESP32)

```
PING                        -> PONG flashcom-esp32 <ver>
PLAY <loop> <gapMs> <runs>  -> OK ... DONE
STOP                        -> OK
RX <0|1>                    -> OK; device streams "E <runs>" (edge durations)
PIN <tx> <rx> | INV <0|1>   -> OK
```
