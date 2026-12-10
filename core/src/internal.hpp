#pragma once
#include <cstdint>
#include <string>
#include <vector>

#include "flashcom.h"

namespace fc {

// ---- GF(256) / Reed–Solomon ----
uint8_t gf_mul(uint8_t a, uint8_t b);
uint8_t gf_div(uint8_t a, uint8_t b);
uint8_t gf_inv(uint8_t a);
uint8_t gf_pow2(int power);
int rs_encode(const uint8_t* data, int len, int nsym, uint8_t* out);
int rs_decode(uint8_t* buf, int len, int nsym, const int* erasures, int n_erasures);
void lagrange_coeffs(const uint8_t* xs, int k, uint8_t x, uint8_t* c);

// ---- frame layout ----
constexpr int kPreambleBits = 12;  // 1010...
constexpr uint32_t kSync = 0x1ACFFC;  // 24-bit sync word (CCSDS ASM prefix)
constexpr int kSyncBits = 24;
constexpr int kHeaderLen = 5;
constexpr int kHeaderParity = 2;  // corrects 1 byte error / 2 erasures
constexpr int kHeaderCoded = kHeaderLen + kHeaderParity;
constexpr int kVersion = 2;
constexpr int kGapChips = 6;
constexpr int kNonceLen = 4;
constexpr int kMacLen = 6;
constexpr int kCryptoOverhead = kNonceLen + kMacLen;

struct Header {
  uint8_t flags = 0;
  uint8_t sender = 0;
  uint8_t seq = 0;
  uint8_t chan = 0;
  uint8_t body_len = 0;   // bytes of data in the body (fountain frames: 2 + packet)
  uint8_t fec_level = 1;  // 0..3 -> 12/25/50/100 % parity
  // derived
  uint8_t nsym = 0;
  uint8_t frag_idx = 0;   // fountain: carried in the first two body bytes
  uint8_t frag_k = 0;

  void pack(uint8_t out[kHeaderLen]) const;
  bool unpack(const uint8_t in[kHeaderLen]);
};

int nsym_for(int data_len, int fec_percent);
int fec_level_for(int fec_percent);
int nsym_for_level(int data_len, int level);
inline int body_coded_len(int body_len, int nsym) { return body_len + 2 + nsym; }

// ---- line codes ----
int chips_per_symbol(int mod);
int bits_per_symbol(int mod);
void encode_symbol(int mod, uint32_t bits, std::vector<uint8_t>& chips);
// returns true when the chip pattern is a valid symbol; `bits` always gets a best guess.
bool decode_symbol(int mod, const uint8_t* chips, uint32_t& bits);

// Encodes one complete frame (preamble, sync, header, body) into chips (no gaps).
void frame_chips(int mod, const Header& h, const uint8_t* data, std::vector<uint8_t>& chips);
// chips -> signed µs runs, appended. Leading/trailing OFF gaps given in chips.
void chips_to_runs(const std::vector<uint8_t>& chips, float chip_rate, std::vector<int32_t>& runs);
void append_run(std::vector<int32_t>& runs, int32_t signed_us);

// ---- crypto ----
struct Keys {
  uint8_t enc[32];
  uint8_t mac[32];
  uint8_t chan;
};
void derive_subkeys(const uint8_t key[32], Keys& k);
// out must hold len + kCryptoOverhead bytes.
void seal(const Keys& k, uint8_t sender, uint8_t seq, const uint8_t nonce[kNonceLen], const uint8_t* plain,
          int len, uint8_t* out);
// returns plaintext length or -1 on MAC failure.
int open(const Keys& k, uint8_t sender, uint8_t seq, const uint8_t* in, int len, uint8_t* out);

// ---- morse ----
const char* morse_for(char c);
char morse_lookup(const std::string& code);

}  // namespace fc
