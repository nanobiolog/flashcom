// Reed–Solomon over GF(2^8) (primitive poly 0x11d, generator 2, fcr 0) with
// errors-and-erasures decoding (Berlekamp–Massey + Forney), plus Lagrange
// interpolation used by the fountain (MDS erasure) layer.
#include "internal.hpp"

#include <algorithm>
#include <vector>

namespace fc {

namespace {
struct Tables {
  uint8_t exp[512];
  uint8_t log[256];
  Tables() {
    int x = 1;
    for (int i = 0; i < 255; i++) {
      exp[i] = (uint8_t)x;
      log[x] = (uint8_t)i;
      x <<= 1;
      if (x & 0x100) x ^= 0x11d;
    }
    for (int i = 255; i < 512; i++) exp[i] = exp[i - 255];
    log[0] = 0;
  }
};
const Tables& T() {
  static Tables t;
  return t;
}
}  // namespace

uint8_t gf_mul(uint8_t a, uint8_t b) {
  if (!a || !b) return 0;
  return T().exp[T().log[a] + T().log[b]];
}
uint8_t gf_div(uint8_t a, uint8_t b) {
  if (!a) return 0;
  // b == 0 is a programming error; callers guard.
  return T().exp[(T().log[a] + 255 - T().log[b]) % 255];
}
uint8_t gf_pow2(int power) {  // 2^power, power may be negative
  int p = power % 255;
  if (p < 0) p += 255;
  return T().exp[p];
}
uint8_t gf_inv(uint8_t a) { return T().exp[255 - T().log[a]]; }

using Poly = std::vector<uint8_t>;  // index 0 = highest degree coefficient

static uint8_t poly_eval(const Poly& p, uint8_t x) {
  uint8_t y = p.empty() ? 0 : p[0];
  for (size_t i = 1; i < p.size(); i++) y = gf_mul(y, x) ^ p[i];
  return y;
}
static Poly poly_scale(const Poly& p, uint8_t x) {
  Poly r(p.size());
  for (size_t i = 0; i < p.size(); i++) r[i] = gf_mul(p[i], x);
  return r;
}
static Poly poly_add(const Poly& p, const Poly& q) {
  Poly r(std::max(p.size(), q.size()), 0);
  for (size_t i = 0; i < p.size(); i++) r[i + r.size() - p.size()] = p[i];
  for (size_t i = 0; i < q.size(); i++) r[i + r.size() - q.size()] ^= q[i];
  return r;
}
static Poly poly_mul(const Poly& p, const Poly& q) {
  Poly r(p.size() + q.size() - 1, 0);
  for (size_t j = 0; j < q.size(); j++)
    for (size_t i = 0; i < p.size(); i++) r[i + j] ^= gf_mul(p[i], q[j]);
  return r;
}

static Poly generator(int nsym) {
  Poly g{1};
  for (int i = 0; i < nsym; i++) g = poly_mul(g, Poly{1, gf_pow2(i)});
  return g;
}

int rs_encode(const uint8_t* data, int len, int nsym, uint8_t* out) {
  if (len < 0 || nsym < 0 || len + nsym > 255) return -1;
  for (int i = 0; i < len; i++) out[i] = data[i];
  if (nsym == 0) return len;
  static thread_local std::vector<Poly> cache(256);
  Poly& gen = cache[nsym];
  if (gen.empty()) gen = generator(nsym);
  std::vector<uint8_t> buf(len + nsym, 0);
  std::copy(data, data + len, buf.begin());
  for (int i = 0; i < len; i++) {
    uint8_t coef = buf[i];
    if (coef)
      for (size_t j = 1; j < gen.size(); j++) buf[i + j] ^= gf_mul(gen[j], coef);
  }
  for (int i = 0; i < nsym; i++) out[len + i] = buf[len + i];
  return len + nsym;
}

static Poly calc_syndromes(const Poly& msg, int nsym) {
  Poly s(nsym + 1, 0);  // s[0] padding
  for (int i = 0; i < nsym; i++) s[i + 1] = poly_eval(msg, gf_pow2(i));
  return s;
}

static Poly errata_locator(const std::vector<int>& coef_pos) {
  Poly loc{1};
  for (int i : coef_pos) loc = poly_mul(loc, poly_add(Poly{1}, Poly{gf_pow2(i), 0}));
  return loc;
}

static Poly error_evaluator(const Poly& synd, const Poly& err_loc, int nsym) {
  Poly prod = poly_mul(synd, err_loc);
  // remainder of division by x^(nsym+1): last nsym+1 coefficients
  int keep = nsym + 1;
  if ((int)prod.size() <= keep) return prod;
  return Poly(prod.end() - keep, prod.end());
}

static bool correct_errata(Poly& msg, const Poly& synd, const std::vector<int>& err_pos) {
  int n = (int)msg.size();
  std::vector<int> coef_pos;
  for (int p : err_pos) coef_pos.push_back(n - 1 - p);
  Poly err_loc = errata_locator(coef_pos);
  Poly synd_rev(synd.rbegin(), synd.rend());
  Poly ev = error_evaluator(synd_rev, err_loc, (int)err_loc.size() - 1);
  Poly err_eval(ev.rbegin(), ev.rend());
  std::vector<uint8_t> X;
  for (int cp : coef_pos) X.push_back(gf_pow2(-(255 - cp)));
  std::vector<uint8_t> E(n, 0);
  for (size_t i = 0; i < X.size(); i++) {
    uint8_t Xi_inv = gf_inv(X[i]);
    uint8_t loc_prime = 1;
    for (size_t j = 0; j < X.size(); j++)
      if (j != i) loc_prime = gf_mul(loc_prime, 1 ^ gf_mul(Xi_inv, X[j]));
    Poly ee_rev(err_eval.rbegin(), err_eval.rend());
    uint8_t y = poly_eval(ee_rev, Xi_inv);
    y = gf_mul(X[i], y);
    if (loc_prime == 0) return false;
    E[err_pos[i]] = gf_div(y, loc_prime);
  }
  for (int i = 0; i < n; i++) msg[i] ^= E[i];
  return true;
}

static bool find_error_locator(const Poly& synd, int nsym, int erase_count, Poly& out) {
  Poly err_loc{1}, old_loc{1};
  int synd_shift = (int)synd.size() > nsym ? (int)synd.size() - nsym : 0;
  for (int i = 0; i < nsym - erase_count; i++) {
    int K = i + synd_shift;
    uint8_t delta = synd[K];
    for (size_t j = 1; j < err_loc.size(); j++)
      delta ^= gf_mul(err_loc[err_loc.size() - 1 - j], synd[K - j]);
    old_loc.push_back(0);
    if (delta) {
      if (old_loc.size() > err_loc.size()) {
        Poly new_loc = poly_scale(old_loc, delta);
        old_loc = poly_scale(err_loc, gf_inv(delta));
        err_loc = new_loc;
      }
      err_loc = poly_add(err_loc, poly_scale(old_loc, delta));
    }
  }
  while (!err_loc.empty() && err_loc[0] == 0) err_loc.erase(err_loc.begin());
  int errs = (int)err_loc.size() - 1;
  if ((errs - erase_count) * 2 + erase_count > nsym) return false;
  out = err_loc;
  return true;
}

static Poly forney_syndromes(const Poly& synd, const std::vector<int>& pos, int n) {
  Poly f(synd.begin() + 1, synd.end());
  for (int p : pos) {
    uint8_t x = gf_pow2(n - 1 - p);
    for (size_t j = 0; j + 1 < f.size(); j++) f[j] = gf_mul(f[j], x) ^ f[j + 1];
  }
  return f;
}

int rs_decode(uint8_t* buf, int len, int nsym, const int* erasures, int n_erasures) {
  if (len <= nsym || len > 255 || nsym < 0) return -1;
  if (nsym == 0) return 0;
  if (n_erasures > nsym) return -1;
  Poly msg(buf, buf + len);
  std::vector<int> epos;
  for (int i = 0; i < n_erasures; i++) {
    int p = erasures[i];
    if (p < 0 || p >= len) return -1;
    if (std::find(epos.begin(), epos.end(), p) != epos.end()) continue;
    epos.push_back(p);
    msg[p] = 0;
  }
  Poly synd = calc_syndromes(msg, nsym);
  if (*std::max_element(synd.begin(), synd.end()) == 0) {
    // Erased bytes that happened to be zero count as corrected.
    int c = 0;
    for (int p : epos) c += (buf[p] != 0);
    std::copy(msg.begin(), msg.end(), buf);
    return c;
  }
  Poly fsynd = forney_syndromes(synd, epos, len);
  Poly err_loc;
  if (!find_error_locator(fsynd, nsym, (int)epos.size(), err_loc)) return -2;
  Poly loc_rev(err_loc.rbegin(), err_loc.rend());
  std::vector<int> err_pos;
  int errs = (int)loc_rev.size() - 1;
  for (int i = 0; i < len; i++)
    if (poly_eval(loc_rev, gf_pow2(i)) == 0) err_pos.push_back(len - 1 - i);
  if ((int)err_pos.size() != errs) return -3;
  std::vector<int> all = epos;
  all.insert(all.end(), err_pos.begin(), err_pos.end());
  if (!correct_errata(msg, synd, all)) return -4;
  synd = calc_syndromes(msg, nsym);
  if (*std::max_element(synd.begin(), synd.end()) != 0) return -5;
  int corrected = 0;
  for (int i = 0; i < len; i++) corrected += (msg[i] != buf[i]);
  std::copy(msg.begin(), msg.end(), buf);
  return corrected;
}

// Lagrange basis coefficients: value(x) = sum_i c_i * values_i, points xs (distinct).
void lagrange_coeffs(const uint8_t* xs, int k, uint8_t x, uint8_t* c) {
  for (int i = 0; i < k; i++) {
    uint8_t num = 1, den = 1;
    for (int m = 0; m < k; m++) {
      if (m == i) continue;
      num = gf_mul(num, x ^ xs[m]);
      den = gf_mul(den, xs[i] ^ xs[m]);
    }
    c[i] = gf_div(num, den);
  }
}

}  // namespace fc

extern "C" {
int fc_rs_encode(const uint8_t* data, int len, int nsym, uint8_t* out) {
  return fc::rs_encode(data, len, nsym, out);
}
int fc_rs_decode(uint8_t* buf, int len, int nsym, const int* erasures, int n_erasures) {
  return fc::rs_decode(buf, len, nsym, erasures, n_erasures);
}
uint16_t fc_crc16(const uint8_t* data, int len) {
  uint16_t crc = 0xFFFF;
  for (int i = 0; i < len; i++) {
    crc ^= (uint16_t)data[i] << 8;
    for (int b = 0; b < 8; b++) crc = (crc & 0x8000) ? (uint16_t)((crc << 1) ^ 0x1021) : (uint16_t)(crc << 1);
  }
  return crc;
}
}
