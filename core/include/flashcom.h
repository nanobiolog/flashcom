/*
 * FlashCom core — optical (light on/off) messaging.
 *
 * Portable C API shared by the Flutter app (dart:ffi), the Android JNI bridge
 * and host tools. All signal processing (line coding, framing, Reed–Solomon,
 * fountain erasure coding, encryption, light tracking, demodulation) lives here.
 *
 * Light schedules ("runs") are int32 arrays of signed microsecond durations:
 *   +d  = light ON  for d µs
 *   -d  = light OFF for d µs
 * The same format is used for transmit schedules and for edge streams coming
 * from external receivers (ESP32 photodiode).
 */
#ifndef FLASHCOM_H
#define FLASHCOM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#define FC_API __declspec(dllexport)
#else
#define FC_API __attribute__((visibility("default")))
#endif

#define FC_VERSION 1

/* Modulations / line codes */
#define FC_MOD_MANCHESTER 0 /* 1 bit = 2 chips, self clocking (default) */
#define FC_MOD_PPM4 1       /* 2 bits = 4 chips, one ON chip: 25% duty, low heat */
#define FC_MOD_MORSE 2      /* human readable, text only, no FEC / crypto */

/* Frame header flags */
#define FC_FLAG_ENC 0x01      /* payload encrypted (XChaCha20 + BLAKE2b MAC) */
#define FC_FLAG_FOUNTAIN 0x02 /* frame is one packet of an erasure-coded message */
#define FC_FLAG_CALIB 0x04    /* calibration / link test frame */
#define FC_FLAG_ACK 0x08      /* acknowledgement */

/* fc_message.status */
#define FC_STATUS_PLAIN 0     /* unencrypted message */
#define FC_STATUS_DECRYPTED 1 /* encrypted, key matched, MAC ok */
#define FC_STATUS_NO_KEY 2    /* encrypted for a channel we do not have the key for */
#define FC_STATUS_AUTH_FAIL 3 /* key matched channel but MAC failed */

/* Errors */
#define FC_ERR_ARG -1
#define FC_ERR_CAPACITY -2
#define FC_ERR_TOO_LONG -3

#define FC_MAX_BODY 200     /* max payload bytes per frame */
#define FC_MAX_MESSAGE 4096 /* max message bytes (fountain) */
#define FC_KEY_BYTES 32

typedef struct {
  uint8_t modulation;  /* FC_MOD_* */
  uint8_t sender_id;   /* 0..255 */
  uint8_t seq;         /* message id, increment per message */
  uint8_t fec_percent; /* Reed–Solomon parity as % of data, 0..100 (min 2 parity bytes) */
  uint8_t flags;       /* extra FC_FLAG_* (CALIB, ACK); ENC is set automatically when key given */
  uint8_t reserved[3];
  float chip_rate;     /* chips per second (light slots per second) */
} fc_tx_params;

FC_API int fc_version(void);

/* ---------- crypto ---------- */
/* Argon2id(passphrase) -> 32 byte key. Slow on purpose (~8 MiB, 3 passes). Returns 0 on success. */
FC_API int fc_derive_key(const char* passphrase, uint8_t out_key[FC_KEY_BYTES]);
/* 8-bit channel tag derived from the key (0 is reserved for "no key"). */
FC_API uint8_t fc_channel_tag(const uint8_t key[FC_KEY_BYTES]);

/* ---------- transmit ----------
 * All builders return the number of runs written to `runs` or a negative FC_ERR_*.
 * `key` may be NULL (plain text). `random8` supplies 8 bytes of randomness for the nonce
 * (may be NULL -> derived from time; callers should pass real randomness).
 */
FC_API int fc_build_message(const fc_tx_params* p, const uint8_t* key, const uint8_t* random8,
                            const uint8_t* msg, int len, int32_t* runs, int cap);

/* Erasure-coded broadcast: message is split into K packets of `packet_size` bytes and
 * `n_packets` (>= K, <= 255) frames are generated. Any K received frames rebuild the message. */
FC_API int fc_build_fountain(const fc_tx_params* p, const uint8_t* key, const uint8_t* random8,
                             const uint8_t* msg, int len, int packet_size, int n_packets,
                             int32_t* runs, int cap);

/* Morse code (ITU). dot = 1 chip. Unknown characters are skipped. */
FC_API int fc_build_morse(const char* text, float chip_rate, int32_t* runs, int cap);

/* Link test ladder: for each rate, `repeats` CALIB frames (payload: rate index + PRBS)
 * separated by a cooldown gap. */
FC_API int fc_build_calib(const float* rates, int n_rates, int repeats, uint8_t modulation,
                          uint8_t sender_id, int cooldown_ms, int32_t* runs, int cap);

/* Upper bound of runs needed for a message of `len` bytes. */
FC_API int fc_runs_capacity(int len);
/* Total duration in µs of a run list. */
FC_API int64_t fc_runs_duration_us(const int32_t* runs, int n);

/* ---------- receive ---------- */
typedef struct fc_rx fc_rx;

#define FC_RX_MODE_TRACK 0       /* detect & track small bright lights (long range, multi sender) */
#define FC_RX_MODE_WHOLE_FRAME 1 /* single pseudo track = mean luma of the centre region (calibration) */

typedef struct {
  int32_t mode;          /* FC_RX_MODE_* */
  int32_t max_tracks;    /* <= 16 */
  int32_t min_level;     /* absolute luma floor for detection (default 48) */
  int32_t min_contrast;  /* min on/off luma difference for a track to demodulate (default 10) */
  int32_t max_blob_area; /* max blob area in full-res pixels (0 = auto, 1.5% of the frame) */
  int32_t track_radius;  /* association radius in px (default 24) */
  int32_t sample_radius; /* half size of the sampling window in px (default 5) */
  int32_t lost_ms;       /* drop a track after this long without being seen ON (default 6000) */
  int32_t roi_percent;   /* WHOLE_FRAME: size of centre region in % of frame (default 30) */
} fc_rx_config;

typedef struct {
  int32_t id;
  float x, y;           /* full-res pixel position */
  float level;          /* last sampled luma */
  float contrast;       /* hi - lo envelope */
  int32_t on;           /* binarized state */
  int32_t frames_ok;    /* frames successfully decoded on this track */
  int32_t syncs;        /* sync words seen */
  float chip_rate;      /* rate of the last decoder that locked (0 = none) */
  int32_t modulation;   /* line code of last lock */
  int32_t receiving;    /* 1 while a frame is being collected */
  float progress;       /* 0..1 progress of the frame being collected */
  uint8_t sender;       /* sender id of last decoded frame */
  uint8_t has_sender;
  uint8_t reserved[2];
  int64_t last_on_ns;
  char morse[64];       /* tail of decoded Morse text (NUL terminated) */
} fc_track_info;

typedef struct {
  int32_t track_id;
  uint8_t sender;
  uint8_t seq;
  uint8_t flags;
  uint8_t channel;
  uint8_t modulation;
  uint8_t status;       /* FC_STATUS_* */
  uint16_t corrected;   /* symbols corrected by FEC (sum over frames) */
  float chip_rate;
  int32_t frames;       /* frames used (fountain: packets) */
  int32_t len;
  int64_t ts_ns;
  uint8_t data[FC_MAX_MESSAGE];
} fc_message;

FC_API void fc_rx_default_config(fc_rx_config* cfg);
FC_API fc_rx* fc_rx_create(const fc_rx_config* cfg);
FC_API void fc_rx_destroy(fc_rx* rx);
FC_API void fc_rx_reset(fc_rx* rx);
/* key may be NULL to clear. */
FC_API void fc_rx_set_key(fc_rx* rx, const uint8_t* key);
/* Chip rates the camera demodulator bank tries (default ladder 4..60 Hz). */
FC_API void fc_rx_set_rates(fc_rx* rx, const float* rates, int n);
/* Chip rates tried on external edge channels (default 50..4000 Hz). */
FC_API void fc_rx_set_ext_rates(fc_rx* rx, const float* rates, int n);

/* Feed one camera frame (8-bit luma plane). ts_ns = sensor timestamp. */
FC_API int fc_rx_process_frame(fc_rx* rx, const uint8_t* y, int width, int height, int stride,
                               int64_t ts_ns);
/* Feed a single luma sample for an explicit track (simulator / photometer path). */
FC_API int fc_rx_process_sample(fc_rx* rx, int track_id, float luma, int64_t ts_ns);
/* Feed runs from an external receiver (ESP32 photodiode edges). channel >= 0. */
FC_API int fc_rx_push_runs(fc_rx* rx, int channel, const int32_t* runs, int n, int64_t ts_ns);

FC_API int fc_rx_get_tracks(fc_rx* rx, fc_track_info* out, int cap);
/* Returns 1 and fills `out` if a message is pending, else 0. */
FC_API int fc_rx_poll_message(fc_rx* rx, fc_message* out);
/* Lock the tracker to one track id (-1 = all). Other tracks are still tracked but not decoded. */
FC_API void fc_rx_focus(fc_rx* rx, int track_id);
/* Measured average frame rate. */
FC_API float fc_rx_fps(fc_rx* rx);

/* ---------- utilities (exposed for tests / tools) ---------- */
FC_API uint16_t fc_crc16(const uint8_t* data, int len);
/* RS encode: writes len+nsym bytes. Returns total or <0. */
FC_API int fc_rs_encode(const uint8_t* data, int len, int nsym, uint8_t* out);
/* RS decode in place (len includes parity). erasures: positions (may be NULL).
 * Returns number of corrected symbols, or <0 if uncorrectable. */
FC_API int fc_rs_decode(uint8_t* buf, int len, int nsym, const int* erasures, int n_erasures);

#ifdef __cplusplus
}
#endif
#endif
