# External hardware (optional)

The phone does all the coding. The ESP32 only plays µs schedules and timestamps light edges, so the firmware is tiny and the same protocol works with phones, lasers and photodiodes.

## Flashing

Download `flashcom-firmware-<board>.bin` from a release, or build it yourself:

```bash
pip install platformio
pio run -d firmware/esp32 -e esp32dev -t upload
```

The board starts an access point named `FlashCom-XXXX` (password `flashcom`; change `AP_PASS` before deploying). The WebSocket is at `ws://192.168.4.1:81`. USB serial runs at 921600 baud. Android connects over a USB OTG cable; CP210x, CH340, FTDI and native USB CDC all work.

## Transmitter: laser diode or LED

```
ESP32 GPIO4 ──1kΩ──┤ N‑MOSFET (e.g. IRLZ44N / AO3400) gate
                   │ 100 kΩ gate → GND
Laser/LED module + ── Vbat (with its own current limiter/driver)
Laser/LED module − ── MOSFET drain,  source → GND
```

* An LED with a reflector or a small lens (or a cheap zoomable "tactical" flashlight head) is eye‑safer and easier to aim than a laser, and is visible for kilometres at night.
* Rates of 1–4 kHz work with a photodiode receiver. A phone camera receiver needs ≤ 30 Hz.
* Use `INV 1` if your driver is active‑low.

## Receiver: photodiode

```
BPW34 / SFH203 photodiode → transimpedance amp (e.g. MCP6001, 1 MΩ feedback)
→ comparator / Schmitt trigger (or the op‑amp as comparator with hysteresis) → ESP32 GPIO5
```

* Put the photodiode at the focus of a lens (a magnifier or binocular objective) to get long range and to reject ambient light. Add a red or IR filter that matches the transmitter.
* The ESP32 timestamps every edge and streams `E <durations>` to the phone, which decodes with the same core (rates 50 Hz to 4 kHz are tried automatically).

## USB UVC camera

Phones that expose external cameras through Camera2 (many Android 14+ devices) show them as **External** in *Devices*. Select one there to use a telephoto/astro camera as the receiver.

## Laser safety ⚠

* Never aim at people, animals, vehicles or aircraft. It is illegal in most countries and can blind.
* Prefer Class 1/2 (< 1 mW visible) lasers, or spread the beam with a diffuser. Above 5 mW (Class 3R+) is dangerous for eyes even briefly.
* Aim at the receiver's photodiode lens, never at a person holding a phone.
* Check local regulations before using lasers outdoors.
