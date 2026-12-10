// Transmit side: framing, line codes, crypto, Morse and schedule builders.
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

#include "../third_party/monocypher.h"
#include "internal.hpp"

namespace fc {

// ---------------- header ----------------
// v2 header (5 bytes): [ver:2 | flags:4 | fec_level:2] sender seq chan body_len
void Header::pack(uint8_t o[kHeaderLen]) const {
  o[0] = (uint8_t)((kVersion << 6) | ((flags & 0x0f) << 2) | (fec_level & 3));
  o[1] = sender;
  o[2] = seq;
  o[3] = chan;
  o[4] = body_len;
}

bool Header::unpack(const uint8_t i[kHeaderLen]) {
  if ((i[0] >> 6) != kVersion) return false;
  flags = (i[0] >> 2) & 0x0f;
  fec_level = i[0] & 3;
  sender = i[1];
  seq = i[2];
  chan = i[3];
  body_len = i[4];
  if (body_len > FC_MAX_BODY) return false;
  nsym = (uint8_t)nsym_for_level(body_len, fec_level);
  if (body_coded_len(body_len, nsym) > 255) return false;
  if ((flags & FC_FLAG_FOUNTAIN) && body_len < 3) return false;
  return true;
}

int nsym_for(int data_len, int fec_percent) {
  int coded = data_len + 2;
  int n = (int)std::ceil(coded * std::max(0, std::min(100, fec_percent)) / 100.0);
  n = std::max(2, n);
  if (n & 1) n++;
  n = std::min(n, 255 - coded);
  return std::max(0, n);
}

static const int kFecPercent[4] = {12, 25, 50, 100};

int fec_level_for(int pct) { return pct <= 18 ? 0 : pct <= 37 ? 1 : pct <= 75 ? 2 : 3; }

int nsym_for_level(int data_len, int level) { return nsym_for(data_len, kFecPercent[level & 3]); }

// ---------------- line codes ----------------
int chips_per_symbol(int mod) { return mod == FC_MOD_PPM4 ? 4 : 2; }
int bits_per_symbol(int mod) { return mod == FC_MOD_PPM4 ? 2 : 1; }

void encode_symbol(int mod, uint32_t bits, std::vector<uint8_t>& chips) {
  if (mod == FC_MOD_PPM4) {
    for (int i = 0; i < 4; i++) chips.push_back(i == (int)(bits & 3) ? 1 : 0);
  } else {  // Manchester (IEEE 802.3 style inverted: 1 = ON->OFF)
    if (bits & 1) {
      chips.push_back(1);
      chips.push_back(0);
    } else {
      chips.push_back(0);
      chips.push_back(1);
    }
  }
}

bool decode_symbol(int mod, const uint8_t* c, uint32_t& bits) {
  if (mod == FC_MOD_PPM4) {
    int ones = c[0] + c[1] + c[2] + c[3];
    int pos = 0;
    for (int i = 0; i < 4; i++)
      if (c[i]) {
        pos = i;
        break;
      }
    bits = (uint32_t)pos;
    return ones == 1;
  }
  bits = c[0] ? 1u : 0u;
  return c[0] != c[1];
}

static void push_bits(int mod, uint32_t value, int nbits, std::vector<uint8_t>& chips) {
  int bps = bits_per_symbol(mod);
  for (int i = nbits - bps; i >= 0; i -= bps) {
    uint32_t sym = (value >> i) & ((1u << bps) - 1);
    encode_symbol(mod, sym, chips);
  }
}

void frame_chips(int mod, const Header& h, const uint8_t* data, std::vector<uint8_t>& chips) {
  push_bits(mod, 0xAAA, kPreambleBits, chips);
  push_bits(mod, kSync, kSyncBits, chips);
  uint8_t hdr[kHeaderCoded];
  h.pack(hdr);
  rs_encode(hdr, kHeaderLen, kHeaderParity, hdr);
  for (int i = 0; i < kHeaderCoded; i++) push_bits(mod, hdr[i], 8, chips);
  uint8_t body[255];
  std::memcpy(body, data, h.body_len);
  uint16_t crc = fc_crc16(data, h.body_len);
  body[h.body_len] = (uint8_t)(crc >> 8);
  body[h.body_len + 1] = (uint8_t)(crc & 0xff);
  rs_encode(body, h.body_len + 2, h.nsym, body);
  int total = body_coded_len(h.body_len, h.nsym);
  for (int i = 0; i < total; i++) push_bits(mod, body[i], 8, chips);
}

void append_run(std::vector<int32_t>& runs, int32_t us) {
  if (us == 0) return;
  if (!runs.empty() && ((runs.back() > 0) == (us > 0))) {
    runs.back() += us;
  } else {
    runs.push_back(us);
  }
}

void chips_to_runs(const std::vector<uint8_t>& chips, float chip_rate, std::vector<int32_t>& runs) {
  const double T = 1e6 / chip_rate;
  size_t i = 0;
  while (i < chips.size()) {
    size_t j = i;
    while (j < chips.size() && chips[j] == chips[i]) j++;
    // boundaries on an absolute grid so rounding never accumulates
    int32_t d = (int32_t)(std::llround(j * T) - std::llround(i * T));
    append_run(runs, chips[i] ? d : -d);
    i = j;
  }
}

// ---------------- crypto ----------------
void derive_subkeys(const uint8_t key[32], Keys& k) {
  crypto_blake2b_keyed(k.enc, 32, key, 32, (const uint8_t*)"flashcom-enc", 12);
  crypto_blake2b_keyed(k.mac, 32, key, 32, (const uint8_t*)"flashcom-mac", 12);
  uint8_t c[8];
  crypto_blake2b_keyed(c, 8, key, 32, (const uint8_t*)"flashcom-chan", 13);
  k.chan = c[0] == 0 ? 1 : c[0];
}

// payload = nonce(4) || XChaCha20(ct) || BLAKE2b-48 MAC. The 24 byte XChaCha nonce is
// nonce || sender || seq || chan || 'F' || 0...: (sender, seq, 32 random bits) never repeats
// in practice for a hand-operated link, and the short MAC is a deliberate trade-off for a
// channel that carries a few bits per second.
static void make_nonce(uint8_t n24[24], const uint8_t* nonce, uint8_t sender, uint8_t seq, uint8_t chan) {
  std::memset(n24, 0, 24);
  std::memcpy(n24, nonce, kNonceLen);
  n24[kNonceLen] = sender;
  n24[kNonceLen + 1] = seq;
  n24[kNonceLen + 2] = chan;
  n24[kNonceLen + 3] = 0x46;  // 'F'
}

static void mac(const Keys& k, uint8_t sender, uint8_t seq, const uint8_t* nonce, const uint8_t* ct, int len,
                uint8_t out[kMacLen]) {
  crypto_blake2b_ctx ctx;
  crypto_blake2b_keyed_init(&ctx, kMacLen, k.mac, 32);
  uint8_t ad[3] = {sender, seq, k.chan};
  crypto_blake2b_update(&ctx, ad, 3);
  crypto_blake2b_update(&ctx, nonce, kNonceLen);
  crypto_blake2b_update(&ctx, ct, (size_t)len);
  crypto_blake2b_final(&ctx, out);
}

void seal(const Keys& k, uint8_t sender, uint8_t seq, const uint8_t nonce[kNonceLen], const uint8_t* plain,
          int len, uint8_t* out) {
  uint8_t n24[24];
  make_nonce(n24, nonce, sender, seq, k.chan);
  std::memcpy(out, nonce, kNonceLen);
  crypto_chacha20_x(out + kNonceLen, plain, (size_t)len, k.enc, n24, 0);
  mac(k, sender, seq, nonce, out + kNonceLen, len, out + kNonceLen + len);
}

int open(const Keys& k, uint8_t sender, uint8_t seq, const uint8_t* in, int len, uint8_t* out) {
  if (len < kCryptoOverhead) return -1;
  int n = len - kCryptoOverhead;
  uint8_t m[kMacLen];
  mac(k, sender, seq, in, in + kNonceLen, n, m);
  uint8_t diff = 0;
  for (int i = 0; i < kMacLen; i++) diff |= (uint8_t)(m[i] ^ in[kNonceLen + n + i]);
  if (diff) return -1;
  uint8_t n24[24];
  make_nonce(n24, in, sender, seq, k.chan);
  crypto_chacha20_x(out, in + kNonceLen, (size_t)n, k.enc, n24, 0);
  return n;
}

// ---------------- morse ----------------
namespace {
struct MorseEntry {
  char c;
  const char* code;
};
const MorseEntry kMorse[] = {
    {'A', ".-"},     {'B', "-..."},   {'C', "-.-."},   {'D', "-.."},    {'E', "."},
    {'F', "..-."},   {'G', "--."},    {'H', "...."},   {'I', ".."},     {'J', ".---"},
    {'K', "-.-"},    {'L', ".-.."},   {'M', "--"},     {'N', "-."},     {'O', "---"},
    {'P', ".--."},   {'Q', "--.-"},   {'R', ".-."},    {'S', "..."},    {'T', "-"},
    {'U', "..-"},    {'V', "...-"},   {'W', ".--"},    {'X', "-..-"},   {'Y', "-.--"},
    {'Z', "--.."},   {'0', "-----"},  {'1', ".----"},  {'2', "..---"},  {'3', "...--"},
    {'4', "....-"},  {'5', "....."},  {'6', "-...."},  {'7', "--..."},  {'8', "---.."},
    {'9', "----."},  {'.', ".-.-.-"}, {',', "--..--"}, {'?', "..--.."}, {'\'', ".----."},
    {'!', "-.-.--"}, {'/', "-..-."},  {'(', "-.--."},  {')', "-.--.-"}, {'&', ".-..."},
    {':', "---..."}, {';', "-.-.-."}, {'=', "-...-"},  {'+', ".-.-."},  {'-', "-....-"},
    {'_', "..--.-"}, {'"', ".-..-."}, {'$', "...-..-"}, {'@', ".--.-."},
};
}  // namespace

const char* morse_for(char c) {
  if (c >= 'a' && c <= 'z') c = (char)(c - 32);
  for (const auto& e : kMorse)
    if (e.c == c) return e.code;
  return nullptr;
}

char morse_lookup(const std::string& code) {
  for (const auto& e : kMorse)
    if (code == e.code) return e.c;
  return 0;
}

}  // namespace fc

using namespace fc;

static int copy_out(const std::vector<int32_t>& runs, int32_t* out, int cap) {
  if ((int)runs.size() > cap) return FC_ERR_CAPACITY;
  std::copy(runs.begin(), runs.end(), out);
  return (int)runs.size();
}

static void fill_random(uint8_t* out, int n, const uint8_t* random8) {
  if (random8) {
    std::memcpy(out, random8, n);
    return;
  }
  uint64_t t = (uint64_t)std::chrono::high_resolution_clock::now().time_since_epoch().count();
  uint8_t h[8];
  crypto_blake2b(h, 8, (const uint8_t*)&t, sizeof t);
  std::memcpy(out, h, n);
}

static void append_frame(int mod, const Header& h, const uint8_t* data, float rate,
                         std::vector<int32_t>& runs) {
  std::vector<uint8_t> chips(kGapChips, 0);
  frame_chips(mod, h, data, chips);
  chips.insert(chips.end(), kGapChips, 0);
  chips_to_runs(chips, rate, runs);
}

extern "C" {

int fc_version(void) { return FC_VERSION; }

int fc_derive_key(const char* passphrase, uint8_t out_key[32]) {
  if (!passphrase || !out_key) return FC_ERR_ARG;
  const uint32_t blocks = 8192;  // 8 MiB
  std::vector<uint8_t> work((size_t)blocks * 1024);
  crypto_argon2_config cfg = {CRYPTO_ARGON2_ID, blocks, 3, 1};
  static const uint8_t salt[16] = {'f', 'l', 'a', 's', 'h', 'c', 'o', 'm',
                                   '-', 'k', 'd', 'f', '-', 'v', '1', 0};
  crypto_argon2_inputs in = {(const uint8_t*)passphrase, salt, (uint32_t)std::strlen(passphrase),
                             16};
  crypto_argon2(out_key, 32, work.data(), cfg, in, crypto_argon2_no_extras);
  return 0;
}

uint8_t fc_channel_tag(const uint8_t key[32]) {
  Keys k;
  derive_subkeys(key, k);
  return k.chan;
}

int fc_runs_capacity(int len) { return 2 * (kPreambleBits + kSyncBits + kHeaderCoded * 8 + 16 * (len + kCryptoOverhead + 4)) + 64; }

int64_t fc_runs_duration_us(const int32_t* runs, int n) {
  int64_t t = 0;
  for (int i = 0; i < n; i++) t += runs[i] < 0 ? -(int64_t)runs[i] : runs[i];
  return t;
}

int fc_build_message(const fc_tx_params* p, const uint8_t* key, const uint8_t* random8,
                     const uint8_t* msg, int len, int32_t* runs, int cap) {
  if (!p || !runs || len < 0 || (len && !msg) || p->chip_rate <= 0) return FC_ERR_ARG;
  if (p->modulation == FC_MOD_MORSE) {
    std::string s((const char*)msg, (size_t)len);
    return fc_build_morse(s.c_str(), p->chip_rate, runs, cap);
  }
  int body = len + (key ? kCryptoOverhead : 0);
  if (body > FC_MAX_BODY) return FC_ERR_TOO_LONG;
  Header h;
  h.flags = (uint8_t)(p->flags & ~FC_FLAG_ENC & ~FC_FLAG_FOUNTAIN);
  h.sender = p->sender_id;
  h.seq = p->seq;
  uint8_t data[FC_MAX_BODY];
  if (key) {
    Keys k;
    derive_subkeys(key, k);
    uint8_t nonce[8];
    fill_random(nonce, kNonceLen, random8);
    h.flags |= FC_FLAG_ENC;
    h.chan = k.chan;
    seal(k, h.sender, h.seq, nonce, msg, len, data);
  } else if (len) {
    std::memcpy(data, msg, (size_t)len);
  }
  h.body_len = (uint8_t)body;
  h.fec_level = (uint8_t)fec_level_for(p->fec_percent);
  h.nsym = (uint8_t)nsym_for_level(body, h.fec_level);
  std::vector<int32_t> out;
  append_frame(p->modulation, h, data, p->chip_rate, out);
  return copy_out(out, runs, cap);
}

int fc_build_fountain(const fc_tx_params* p, const uint8_t* key, const uint8_t* random8,
                      const uint8_t* msg, int len, int packet_size, int n_packets, int32_t* runs,
                      int cap) {
  if (!p || !runs || len <= 0 || !msg || p->chip_rate <= 0) return FC_ERR_ARG;
  if (packet_size < 4 || packet_size > FC_MAX_BODY - 2) return FC_ERR_ARG;
  if (p->modulation == FC_MOD_MORSE) return FC_ERR_ARG;
  if (len > FC_MAX_MESSAGE - kCryptoOverhead - 2) return FC_ERR_TOO_LONG;
  Header base;
  base.flags = (uint8_t)((p->flags & ~FC_FLAG_ENC) | FC_FLAG_FOUNTAIN);
  base.sender = p->sender_id;
  base.seq = p->seq;
  std::vector<uint8_t> m;
  if (key) {
    Keys k;
    derive_subkeys(key, k);
    uint8_t nonce[8];
    fill_random(nonce, kNonceLen, random8);
    m.resize((size_t)len + kCryptoOverhead);
    seal(k, base.sender, base.seq, nonce, msg, len, m.data());
    base.flags |= FC_FLAG_ENC;
    base.chan = k.chan;
  } else {
    m.assign(msg, msg + len);
  }
  // 2 byte length prefix, then pad to K * P
  std::vector<uint8_t> buf;
  buf.push_back((uint8_t)(m.size() >> 8));
  buf.push_back((uint8_t)(m.size() & 0xff));
  buf.insert(buf.end(), m.begin(), m.end());
  int K = (int)((buf.size() + packet_size - 1) / packet_size);
  if (K > 255) return FC_ERR_TOO_LONG;
  n_packets = std::max(K, std::min(255, n_packets));
  buf.resize((size_t)K * packet_size, 0);
  std::vector<uint8_t> xs(K), coef(K);
  for (int i = 0; i < K; i++) xs[i] = (uint8_t)i;
  base.body_len = (uint8_t)(packet_size + 2);
  base.fec_level = (uint8_t)fec_level_for(p->fec_percent);
  base.nsym = (uint8_t)nsym_for_level(base.body_len, base.fec_level);
  std::vector<int32_t> out;
  std::vector<uint8_t> body((size_t)packet_size + 2);
  uint8_t* pkt = body.data() + 2;
  for (int j = 0; j < n_packets; j++) {
    body[0] = (uint8_t)j;  // packet index
    body[1] = (uint8_t)K;  // packets needed
    if (j < K) {
      std::memcpy(pkt, &buf[(size_t)j * packet_size], packet_size);
    } else {
      lagrange_coeffs(xs.data(), K, (uint8_t)j, coef.data());
      std::fill(pkt, pkt + packet_size, 0);
      for (int i = 0; i < K; i++)
        for (int b = 0; b < packet_size; b++) pkt[b] ^= gf_mul(coef[i], buf[(size_t)i * packet_size + b]);
    }
    append_frame(p->modulation, base, body.data(), p->chip_rate, out);
  }
  return copy_out(out, runs, cap);
}

int fc_build_morse(const char* text, float chip_rate, int32_t* runs, int cap) {
  if (!text || chip_rate <= 0 || !runs) return FC_ERR_ARG;
  std::vector<uint8_t> chips(7, 0);
  bool first_in_word = true;
  for (const char* c = text; *c; c++) {
    if (*c == ' ' || *c == '\n') {
      if (!first_in_word) chips.insert(chips.end(), 4, 0);  // 3 already added -> 7
      first_in_word = true;
      continue;
    }
    const char* code = morse_for(*c);
    if (!code) continue;
    for (const char* e = code; *e; e++) {
      chips.insert(chips.end(), *e == '-' ? 3 : 1, 1);
      chips.push_back(0);
    }
    chips.insert(chips.end(), 2, 0);  // letter gap = 3
    first_in_word = false;
  }
  chips.insert(chips.end(), 7, 0);
  std::vector<int32_t> out;
  chips_to_runs(chips, chip_rate, out);
  return copy_out(out, runs, cap);
}

int fc_build_calib(const float* rates, int n_rates, int repeats, uint8_t modulation,
                   uint8_t sender_id, int cooldown_ms, int32_t* runs, int cap) {
  if (!rates || n_rates <= 0 || n_rates > 64 || repeats <= 0 || !runs) return FC_ERR_ARG;
  if (modulation == FC_MOD_MORSE) return FC_ERR_ARG;
  std::vector<int32_t> out;
  for (int r = 0; r < n_rates; r++) {
    // short test frame: payload = rate in 0.1 Hz; seq = ladder index; chan = repeat index
    uint8_t payload[2];
    int deci = (int)std::lround(rates[r] * 10);
    payload[0] = (uint8_t)(deci >> 8);
    payload[1] = (uint8_t)(deci & 0xff);
    for (int k = 0; k < repeats; k++) {
      Header h;
      h.flags = FC_FLAG_CALIB;
      h.sender = sender_id;
      h.seq = (uint8_t)r;
      h.chan = (uint8_t)k;
      h.body_len = sizeof payload;
      h.fec_level = 0;
      h.nsym = (uint8_t)nsym_for_level(h.body_len, 0);
      append_frame(modulation, h, payload, rates[r], out);
    }
    append_run(out, -cooldown_ms * 1000);
  }
  return copy_out(out, runs, cap);
}

}  // extern "C"
