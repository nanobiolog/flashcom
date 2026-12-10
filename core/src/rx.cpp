// Receive side: light detection + multi-target tracking, per-track adaptive
// binarization with sub-frame edge interpolation, a bank of run-length
// demodulators (one per candidate chip rate, both line codes), frame sync,
// RS(+erasure) decoding, fountain reassembly, decryption and Morse decoding.
#include <algorithm>
#include <cmath>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <mutex>

#include "internal.hpp"

namespace fc {

struct Frame {
  Header h;
  std::vector<uint8_t> data;
  int corrected = 0;
  float rate = 0;
  int mod = 0;
};

// ---------------- framer: one line code at one chip rate ----------------
class Framer {
 public:
  explicit Framer(int mod) : mod_(mod), cps_(chips_per_symbol(mod)), bps_(bits_per_symbol(mod)) {
    reset();
  }

  void reset() {
    state_ = 0;
    std::memset(reg_, 0, sizeof reg_);
    std::memset(bad_, 0, sizeof bad_);
    bytes_.clear();
    erasures_.clear();
  }

  bool receiving() const { return state_ == 1; }
  float progress() const { return need_ ? (float)bytes_.size() / (float)need_ : 0.f; }

  // returns true when a sync word was just found
  bool push_chip(uint8_t c, float rate, std::vector<Frame>& out) {
    hist_[count_ % 8] = c;
    count_++;
    if (count_ < (uint64_t)cps_) return false;
    int phase = (int)(count_ % cps_);
    uint8_t sym[4];
    for (int i = 0; i < cps_; i++) sym[i] = hist_[(count_ - cps_ + i) % 8];
    uint32_t bits = 0;
    bool valid = decode_symbol(mod_, sym, bits);
    if (state_ == 0) {
      reg_[phase] = (reg_[phase] << bps_) | bits;
      bad_[phase] = (bad_[phase] << bps_) | (valid ? 0u : 1u);
      uint32_t s = (uint32_t)(reg_[phase] & 0xFFFFFF);
      int d = __builtin_popcount(s ^ kSync);
      if (d <= 1) {
        // preamble tail check reduces false locks on noise
        uint32_t pre = (uint32_t)((reg_[phase] >> 24) & 0xFF);
        int dp = __builtin_popcount(pre ^ 0xAA);
        int badc = __builtin_popcountll(bad_[phase] & 0xFFFFFFFFFFull);
        if (dp <= 2 && badc <= 3) {
          state_ = 1;
          phase_ = phase;
          bytes_.clear();
          erasures_.clear();
          cur_ = 0;
          nbits_ = 0;
          cur_bad_ = false;
          need_ = kHeaderCoded;
          have_hdr_ = false;
          return true;
        }
      }
      return false;
    }
    if (phase != phase_) return false;
    cur_ = (cur_ << bps_) | bits;
    nbits_ += bps_;
    if (!valid) cur_bad_ = true;
    if (nbits_ < 8) return false;
    if (cur_bad_) erasures_.push_back((int)bytes_.size());
    bytes_.push_back((uint8_t)(cur_ & 0xff));
    cur_ = 0;
    nbits_ = 0;
    cur_bad_ = false;
    if ((int)bytes_.size() < need_) return false;
    if (!have_hdr_) {
      if (!decode_header()) {
        reset();
        return false;
      }
      return false;
    }
    finish_body(rate, out);
    reset();
    return false;
  }

 private:
  int try_rs(uint8_t* buf, int len, int nsym, const std::vector<int>& er) {
    std::vector<uint8_t> tmp(buf, buf + len);
    int r = -1;
    if (!er.empty() && (int)er.size() <= nsym) {
      r = rs_decode(tmp.data(), len, nsym, er.data(), (int)er.size());
      if (r >= 0) {
        std::copy(tmp.begin(), tmp.end(), buf);
        return r;
      }
      tmp.assign(buf, buf + len);
    }
    r = rs_decode(tmp.data(), len, nsym, nullptr, 0);
    if (r >= 0) std::copy(tmp.begin(), tmp.end(), buf);
    return r;
  }

  bool decode_header() {
    uint8_t hb[kHeaderCoded];
    std::copy(bytes_.begin(), bytes_.begin() + kHeaderCoded, hb);
    std::vector<int> er;
    for (int e : erasures_)
      if (e < kHeaderCoded) er.push_back(e);
    int r = try_rs(hb, kHeaderCoded, kHeaderParity, er);
    if (r < 0) return false;
    if (!hdr_.unpack(hb)) return false;
    hdr_corr_ = r;
    have_hdr_ = true;
    need_ = kHeaderCoded + body_coded_len(hdr_.body_len, hdr_.nsym);
    return true;
  }

  void finish_body(float rate, std::vector<Frame>& out) {
    int n = body_coded_len(hdr_.body_len, hdr_.nsym);
    std::vector<uint8_t> b(bytes_.begin() + kHeaderCoded, bytes_.begin() + kHeaderCoded + n);
    std::vector<int> er;
    for (int e : erasures_)
      if (e >= kHeaderCoded) er.push_back(e - kHeaderCoded);
    int r = try_rs(b.data(), n, hdr_.nsym, er);
    if (r < 0) return;
    uint16_t crc = fc_crc16(b.data(), hdr_.body_len);
    if (((crc >> 8) & 0xff) != b[hdr_.body_len] || (crc & 0xff) != b[hdr_.body_len + 1]) return;
    Frame f;
    f.h = hdr_;
    f.data.assign(b.begin(), b.begin() + hdr_.body_len);
    f.corrected = r + hdr_corr_;
    f.rate = rate;
    f.mod = mod_;
    out.push_back(std::move(f));
  }

  int mod_, cps_, bps_;
  uint8_t hist_[8] = {0};
  uint64_t count_ = 0;
  uint64_t reg_[4];
  uint64_t bad_[4];
  int state_ = 0;
  int phase_ = 0;
  std::vector<uint8_t> bytes_;
  std::vector<int> erasures_;
  uint32_t cur_ = 0;
  int nbits_ = 0;
  bool cur_bad_ = false;
  int need_ = 0;
  bool have_hdr_ = false;
  Header hdr_;
  int hdr_corr_ = 0;
};

// ---------------- demodulator for one chip rate ----------------
// Edges are snapped onto an absolute chip clock (DPLL) rather than rounding each
// run length: timing errors stay local to one edge instead of accumulating into
// chip slips. Rising/falling edges get separate latency bias (torch on/off
// latency differs a lot on phones).
class Demod {
 public:
  explicit Demod(float rate)
      : rate_(rate), T0_(1e6 / rate), T_(1e6 / rate), fr_{Framer(FC_MOD_MANCHESTER), Framer(FC_MOD_PPM4)} {}

  float rate() const { return rate_; }
  double period() const { return T_; }
  int syncs = 0;

  // Re-target this demodulator to a measured chip period and edge bias.
  void retune(double T, double bias) {
    rate_ = (float)(1e6 / T);
    T0_ = T_ = T;
    bias0_ = bias_ = bias;
    fr_[0].reset();
    fr_[1].reset();
    anchored_ = false;
    idle_done_ = false;
  }
  int last_mod = 0;

  bool receiving() const { return fr_[0].receiving() || fr_[1].receiving(); }
  float progress() const { return std::max(fr_[0].progress(), fr_[1].progress()); }

  void reset() {
    fr_[0].reset();
    fr_[1].reset();
    T_ = T0_;
    bias_ = bias0_;
    anchored_ = false;
  }

  // Called every sample with the duration of the still-running level. A long
  // OFF period means the frame is over: complete it without waiting for the next edge.
  void idle(int level, double elapsed_us, std::vector<Frame>& out) {
    if (idle_done_ || level || !anchored_ || elapsed_us < 7.5 * T_) return;
    for (int i = 0; i < 8; i++) feed(0, out);
    fr_[0].reset();
    fr_[1].reset();
    anchored_ = false;
    idle_done_ = true;
  }

  // `level` is the level of the run that just ended at this edge.
  void push_run(int level, double dur_us, std::vector<Frame>& out) {
    t_ += dur_us;
    if (idle_done_) {  // the long OFF run was already consumed by idle()
      idle_done_ = false;
      anchor(level);
      return;
    }
    bool rising = (level == 0);
    double tc = rising ? t_ - bias_ : t_ + bias_;
    if (!anchored_) {
      anchor(level);
      return;
    }
    // ref_ = time of the chip boundary at the previous edge
    long n = std::lround((tc - ref_) / T_);
    if (n > 16) {  // idle gap: flush and re-anchor on this edge
      for (int i = 0; i < 8; i++) feed(0, out);
      fr_[0].reset();
      fr_[1].reset();
      anchor(level);
      return;
    }
    if (n <= 0) return;  // glitch: two edges inside one chip slot
    double err = tc - (ref_ + n * T_);
    ref_ += n * T_ + 0.3 * err;
    T_ += 0.02 * err / (double)n;
    T_ = std::max(T0_ * 0.92, std::min(T0_ * 1.08, T_));
    double b = rising ? err : -err;
    bias_ += 0.1 * b;
    bias_ = std::max(-0.4 * T_, std::min(0.4 * T_, bias_));
    for (long i = 0; i < n; i++) feed((uint8_t)level, out);
  }

 private:
  void anchor(int level) {
    // bias learned while locked onto something else is meaningless: restart from the
    // configured bias (0 for fixed-rate demods, measured for preamble-locked ones)
    bias_ = bias0_;
    ref_ = (level == 0) ? t_ - bias_ : t_ + bias_;
    T_ = T0_;
    anchored_ = true;
  }

  void feed(uint8_t c, std::vector<Frame>& out) {
    for (int k = 0; k < 2; k++) {
      if (fr_[k].push_chip(c, rate_, out)) {
        syncs++;
        last_mod = k == 0 ? FC_MOD_MANCHESTER : FC_MOD_PPM4;
      }
    }
  }

  float rate_;
  double T0_, T_;
  double t_ = 0;     // absolute time of the latest edge (µs, since start)
  double ref_ = 0;   // chip boundary time at the previous edge
  double bias_ = 0;
  double bias0_ = 0;
  bool anchored_ = false;
  bool idle_done_ = false;
  Framer fr_[2];
};

// ---------------- preamble-locked demodulator ----------------
// Watches the run stream for the frame preamble (a steady ON/OFF alternation),
// measures the real chip period and the on/off latency asymmetry from it, and
// configures a Demod exactly for this sender. Works at any chip rate and
// detects the line code (Manchester runs 2:2 chips, PPM-4 runs 1:3).
class AutoDemod {
 public:
  AutoDemod() : d_(10) {}

  bool locked() const { return locked_; }
  const Demod& demod() const { return d_; }
  int locks = 0;

  void push_run(int level, double dur_us, double min_T, std::vector<Frame>& out) {
    hist_.emplace_back(level, dur_us);
    if (hist_.size() > 16) hist_.erase(hist_.begin());
    if (locked_) {
      size_t before = out.size();
      d_.push_run(level, dur_us, out);
      runs_++;
      if (out.size() > before || dur_us > 20 * d_.period() || (!d_.receiving() && runs_ > 48)) unlock();
      return;
    }
    detect(min_T, out);
  }

  void idle(int level, double elapsed_us, std::vector<Frame>& out) {
    if (!locked_) return;
    size_t before = out.size();
    d_.idle(level, elapsed_us, out);
    if (out.size() > before || (!level && elapsed_us > 7.5 * d_.period())) unlock();
  }

 private:
  void unlock() {
    locked_ = false;
    hist_.clear();
  }

  void detect(double min_T, std::vector<Frame>& out) {
    const size_t N = 8;
    if (hist_.size() < N) return;
    double on[N], off[N];
    size_t non = 0, noff = 0;
    for (size_t i = hist_.size() - N; i < hist_.size(); i++)
      (hist_[i].first ? on[non++] : off[noff++]) = hist_[i].second;
    if (non < 3 || noff < 3) return;
    auto steady = [](const double* v, size_t n, double& mean) {
      mean = 0;
      for (size_t i = 0; i < n; i++) mean += v[i];
      mean /= (double)n;
      for (size_t i = 0; i < n; i++)
        if (std::fabs(v[i] - mean) > 0.22 * mean) return false;
      return true;
    };
    double mon, moff;
    if (!steady(on, non, mon) || !steady(off, noff, moff)) return;
    double T = (mon + moff) / 4.0;
    if (T < min_T || T > 600000) return;
    int kon = (mon / moff > 0.5) ? 2 : 1;  // Manchester preamble 2:2, PPM-4 preamble 1:3
    int koff = 4 - kon;
    double bias = ((moff - koff * T) - (mon - kon * T)) / 4.0;
    if (std::fabs(bias) > 0.4 * T) return;
    d_.retune(T, bias);
    locked_ = true;
    locks++;
    runs_ = 0;
    // replay the preamble runs we already saw through the tuned demodulator
    for (size_t i = hist_.size() - N; i < hist_.size(); i++) d_.push_run(hist_[i].first, hist_[i].second, out);
  }

  Demod d_;
  std::vector<std::pair<int, double>> hist_;
  bool locked_ = false;
  int runs_ = 0;
};

// ---------------- Morse decoder (adaptive unit) ----------------
class MorseRx {
 public:
  // Elements are classified when the letter ends, using a unit estimated from
  // both ON durations (dot vs dash) and OFF gaps (the intra-letter gap is 1 unit),
  // so a message that starts with dashes is still read correctly.
  void push_run(int level, double dur_us) {
    if (level) {
      push_hist(ons_, dur_us);
      elems_.push_back(dur_us);
      if (elems_.size() > 8) elems_.clear();
      update_unit();
      return;
    }
    if (dur_us < 3e6) push_hist(offs_, dur_us);
    update_unit();
    if (unit_ <= 0) return;
    if (dur_us < 2.0 * unit_) return;
    emit_letter();
    if (dur_us >= 5.0 * unit_) add(' ');
  }
  const std::string& text() const { return text_; }
  double unit() const { return unit_; }
  void taint() { tainted_ = true; }

  // After a long dark pause the transmission is over: returns the message text
  // if it looks like real Morse (not decoded noise or data traffic).
  bool idle(double elapsed_us, std::string& msg) {
    if (unit_ <= 0 || (pending_.empty() && elems_.empty())) return false;
    if (elapsed_us < std::max(12.0 * unit_, 1.4e6)) return false;
    emit_letter();
    std::string p = pending_;
    pending_.clear();
    bool tainted = tainted_;
    tainted_ = false;
    add(' ');
    while (!p.empty() && p.back() == ' ') p.pop_back();
    while (!p.empty() && p.front() == ' ') p.erase(0, 1);
    int letters = 0, unknown = 0;
    for (char c : p) {
      if (c == '?') unknown++;
      else if (c != ' ') letters++;
    }
    if (tainted || letters < 2 || unknown * 4 > letters) return false;
    msg = p;
    return true;
  }

 private:
  static void push_hist(std::deque<double>& d, double v) {
    d.push_back(v);
    if (d.size() > 16) d.pop_front();
  }

  // mean of the lower cluster (split at the largest ratio gap), or -1 if unimodal
  static double lower_cluster(const std::deque<double>& d, double& minimum) {
    std::vector<double> v(d.begin(), d.end());
    if (v.empty()) return -1;
    std::sort(v.begin(), v.end());
    minimum = v[0];
    double best = 1;
    size_t cut = 0;
    for (size_t i = 1; i < v.size(); i++)
      if (v[i] / v[i - 1] > best) best = v[i] / v[i - 1], cut = i;
    if (best < 1.8) return -1;
    double sum = 0;
    for (size_t i = 0; i < cut; i++) sum += v[i];
    return sum / (double)cut;
  }

  void update_unit() {
    double on_min = 0, off_min = 0;
    double on_dot = lower_cluster(ons_, on_min);
    double off_intra = lower_cluster(offs_, off_min);
    double u = -1;
    if (on_dot > 0) u = on_dot;
    if (off_intra > 0 && (u < 0 || off_intra < u * 0.7)) u = off_intra;
    if (u < 0 && !ons_.empty()) u = (unit_ > 0) ? unit_ : on_min;
    if (u > 0) unit_ = u;
  }

  void emit_letter() {
    if (elems_.empty()) return;
    std::string code;
    for (double e : elems_) code += e < 2.0 * unit_ ? '.' : '-';
    elems_.clear();
    char c = morse_lookup(code);
    add(c ? c : '?');
  }
  void add(char c) {
    if (c == ' ' && (text_.empty() || text_.back() == ' ')) return;
    text_ += c;
    if (text_.size() > 63) text_.erase(0, text_.size() - 63);
    if (!(c == ' ' && pending_.empty())) pending_ += c;
    if (pending_.size() > 400) pending_.erase(0, pending_.size() - 400);
  }
  std::string pending_;
  bool tainted_ = false;
  std::deque<double> ons_, offs_;
  std::vector<double> elems_;
  double unit_ = 0;
  std::string text_;
};

// ---------------- adaptive binarizer ----------------
class Binarizer {
 public:
  float hi = 0, lo = 0, level = 0;
  int state = 0;
  int64_t last_on_ns = 0;
  bool edge_valid() const { return valid_; }
  double last_edge() const { return last_edge_; }

  template <class F>
  void push(int64_t t, float v, float min_contrast, float min_depth, F&& emit) {
    level = v;
    win_.emplace_back(t, v);
    while (!win_.empty() && t - win_.front().first > 2500000000LL) win_.pop_front();
    hi = lo = v;
    for (auto& s : win_) {
      hi = std::max(hi, s.second);
      lo = std::min(lo, s.second);
    }
    float contrast = hi - lo;
    float thr = lo + contrast * 0.5f;
    if (have_prev_) {
      float d = std::fabs(v - prev_v_);
      // noise estimate from small sample-to-sample changes (edges excluded)
      if (d < contrast * 0.25f || contrast < min_contrast) {
        n_mad_++;
        mad_ += std::max(0.05f, 1.0f / (float)n_mad_) * (d - mad_);
      }
    }
    float hyst = std::max(contrast * 0.1f, 2.0f * mad_);
    // Bimodality: on/off light puts few samples in the middle band, noise puts most there.
    int mid = 0;
    if (contrast > 0) {
      float a = lo + 0.3f * contrast, b = hi - 0.3f * contrast;
      for (auto& sm : win_) mid += (sm.second > a && sm.second < b);
    }
    bool bimodal = mid <= (int)(0.3 * win_.size());
    // open needs a clean two-level signal; once open, only a real loss of contrast closes it
    // a real sender switches between dark and bright: require modulation depth too
    // (a saturated static lamp wobbling at 255 is two-level noise, not a signal)
    bool deep = contrast >= min_depth * hi;
    if (open_) open_ = contrast >= min_contrast && contrast >= 3.0f * mad_ && contrast >= 0.6f * min_depth * hi;
    else open_ = contrast >= min_contrast && contrast >= 4.0f * mad_ && n_mad_ >= 8 && bimodal && deep;
    if (!open_) {
      valid_ = false;
      state = 0;
      prev_t_ = t;
      prev_v_ = v;
      have_prev_ = true;
      return;
    }
    int ns = state ? (v > thr - hyst) : (v > thr + hyst);
    if (ns) last_on_ns = t;
    if (ns != state) {
      double te = (double)t;
      if (have_prev_ && v != prev_v_) {
        double frac = (thr - prev_v_) / (double)(v - prev_v_);
        frac = std::max(0.0, std::min(1.0, frac));
        te = prev_t_ + frac * (double)(t - prev_t_);
      }
      if (valid_) emit(state, (te - last_edge_) / 1000.0);
      last_edge_ = te;
      valid_ = true;
      flushed_ = false;
      state = ns;
    } else if (valid_ && !flushed_ && (double)t - last_edge_ > 1.5e9) {
      emit(state, ((double)t - last_edge_) / 1000.0);
      flushed_ = true;
    }
    prev_t_ = t;
    prev_v_ = v;
    have_prev_ = true;
  }

 private:
  std::deque<std::pair<int64_t, float>> win_;
  bool valid_ = false, flushed_ = false, have_prev_ = false;
  double last_edge_ = 0;
  int64_t prev_t_ = 0;
  float prev_v_ = 0;
  float mad_ = 0;
  int n_mad_ = 0;
  bool open_ = false;
};

struct Track {
  int id = 0;
  float x = 0, y = 0;
  int64_t created_ns = 0;
  int64_t last_seen_on = 0;
  bool external = false;
  Binarizer bin;
  std::vector<std::unique_ptr<Demod>> demods;
  AutoDemod autod;
  MorseRx morse;
  int edges = 0;
  int syncs_seen = 0;
  int frames_ok = 0;
  float lock_rate = 0;
  int lock_mod = 0;
  uint8_t sender = 0;
  bool has_sender = false;
  int64_t last_sample_ns = 0;
};

struct FountainSlot {
  int K = 0, P = 0;
  std::map<int, std::vector<uint8_t>> pkts;
  int64_t ts = 0;
  int corrected = 0;
  bool done = false;
  float rate = 0;
  int mod = 0;
};

}  // namespace fc

using namespace fc;

struct fc_rx {
  std::mutex mu;
  fc_rx_config cfg;
  std::vector<float> rates{4, 5, 6, 8, 10, 12, 15, 20, 25, 30, 40, 50, 60};
  std::vector<float> ext_rates{50, 100, 200, 500, 1000, 2000, 4000};
  bool has_key = false;
  Keys keys;
  std::vector<std::unique_ptr<Track>> tracks;
  int next_id = 1;
  int focus = -1;
  double fps = 30;
  int64_t last_frame_ns = 0;
  int64_t now = 0;
  std::deque<std::unique_ptr<fc_message>> queue;
  std::map<uint64_t, int64_t> seen_frames;
  std::map<uint64_t, int64_t> seen_msgs;
  std::map<uint32_t, FountainSlot> fountain;
  std::vector<uint8_t> small, prev_small, act;
  std::vector<uint8_t> visited;

  Track* make_track(float x, float y, bool external, int id = -1) {
    auto t = std::make_unique<Track>();
    t->id = id >= 0 ? id : next_id++;
    t->x = x;
    t->y = y;
    t->created_ns = now;
    t->last_seen_on = now;
    t->external = external;
    for (float r : external ? ext_rates : rates) t->demods.emplace_back(new Demod(r));
    tracks.push_back(std::move(t));
    return tracks.back().get();
  }

  Track* find(int id) {
    for (auto& t : tracks)
      if (t->id == id) return t.get();
    return nullptr;
  }

  double min_period(const Track& t) const { return t.external ? 50.0 : 1.6e6 / fps; }

  void push_run(Track& t, int level, double dur_us) {
    t.edges++;
    bool decode = focus < 0 || focus == t.id;
    if (!decode) return;
    std::vector<Frame> frames;
    t.autod.push_run(level, dur_us, min_period(t), frames);
    for (auto& d : t.demods) {
      if (!t.external && d->rate() > fps / 1.6) continue;
      d->push_run(level, dur_us, frames);
    }
    if (dur_us < 3e6) t.morse.push_run(level, dur_us);
    int syncs = t.autod.demod().syncs;
    for (auto& d : t.demods) syncs += d->syncs;
    if (syncs != t.syncs_seen || !frames.empty()) t.morse.taint();  // this is data traffic, not Morse
    t.syncs_seen = syncs;
    for (auto& f : frames) on_frame(t, f);
  }

  void deliver_morse(Track& t, const std::string& text) {
    auto m = std::make_unique<fc_message>();
    std::memset(m.get(), 0, sizeof(fc_message));
    m->track_id = t.id;
    m->modulation = FC_MOD_MORSE;
    m->status = FC_STATUS_PLAIN;
    m->chip_rate = t.morse.unit() > 0 ? (float)(1e6 / t.morse.unit()) : 0.f;
    m->frames = 1;
    m->ts_ns = now;
    m->len = (int32_t)std::min(text.size(), (size_t)FC_MAX_MESSAGE);
    std::memcpy(m->data, text.data(), (size_t)m->len);
    queue.push_back(std::move(m));
    while (queue.size() > 64) queue.pop_front();
  }

  void on_frame(Track& t, Frame& f) {
    if (f.h.flags & FC_FLAG_FOUNTAIN) {  // packet index / count travel in the body
      f.h.frag_idx = f.data[0];
      f.h.frag_k = f.data[1];
      f.data.erase(f.data.begin(), f.data.begin() + 2);
      if (f.h.frag_k == 0) return;
    }
    uint16_t crc = fc_crc16(f.data.data(), (int)f.data.size());
    uint64_t key = ((uint64_t)f.h.sender << 40) | ((uint64_t)f.h.seq << 32) | ((uint64_t)f.h.frag_idx << 24) |
                   ((uint64_t)f.h.chan << 16) | crc;
    t.frames_ok++;
    t.lock_rate = f.rate;
    t.lock_mod = f.mod;
    t.sender = f.h.sender;
    t.has_sender = true;
    auto it = seen_frames.find(key);
    if (it != seen_frames.end() && now - it->second < 20000000000LL) return;
    seen_frames[key] = now;
    if (f.h.flags & FC_FLAG_FOUNTAIN) {
      on_fountain(t, f);
      return;
    }
    deliver(t, f.h, f.data.data(), (int)f.data.size(), f.corrected, f.rate, f.mod, 1,
            (f.h.flags & FC_FLAG_CALIB) == 0);
  }

  void on_fountain(Track& t, Frame& f) {
    uint32_t key = ((uint32_t)f.h.sender << 16) | ((uint32_t)f.h.seq << 8) | f.h.chan;
    FountainSlot& s = fountain[key];
    if (s.K != f.h.frag_k || s.P != (int)f.data.size() || now - s.ts > 600000000000LL) {
      s = FountainSlot();
      s.K = f.h.frag_k;
      s.P = (int)f.data.size();
    }
    s.ts = now;
    if (s.done) return;
    s.pkts[f.h.frag_idx] = f.data;
    s.corrected += f.corrected;
    s.rate = f.rate;
    s.mod = f.mod;
    if ((int)s.pkts.size() < s.K) return;
    int K = s.K, P = s.P;
    std::vector<uint8_t> xs;
    std::vector<const std::vector<uint8_t>*> vals;
    for (auto& kv : s.pkts) {
      if ((int)xs.size() == K) break;
      xs.push_back((uint8_t)kv.first);
      vals.push_back(&kv.second);
    }
    std::vector<uint8_t> buf((size_t)K * P, 0), coef(K);
    for (int target = 0; target < K; target++) {
      auto direct = s.pkts.find(target);
      if (direct != s.pkts.end()) {
        std::memcpy(&buf[(size_t)target * P], direct->second.data(), P);
        continue;
      }
      lagrange_coeffs(xs.data(), K, (uint8_t)target, coef.data());
      for (int i = 0; i < K; i++)
        for (int b = 0; b < P; b++) buf[(size_t)target * P + b] ^= gf_mul(coef[i], (*vals[i])[b]);
    }
    int mlen = (buf[0] << 8) | buf[1];
    if (mlen + 2 > (int)buf.size()) return;
    s.done = true;
    deliver(t, f.h, buf.data() + 2, mlen, s.corrected, s.rate, s.mod, (int)s.pkts.size(), true);
  }

  void deliver(Track& t, const Header& h, const uint8_t* data, int len, int corrected, float rate,
               int mod, int frames, bool dedupe) {
    if (dedupe) {
      uint64_t key = ((uint64_t)h.sender << 40) | ((uint64_t)h.seq << 32) | ((uint64_t)h.chan << 24) |
                     ((uint64_t)fc_crc16(data, len) << 8) | (uint64_t)(h.flags & FC_FLAG_FOUNTAIN);
      auto it = seen_msgs.find(key);
      if (it != seen_msgs.end() && now - it->second < 120000000000LL) return;
      seen_msgs[key] = now;
    }
    auto m = std::make_unique<fc_message>();
    std::memset(m.get(), 0, sizeof(fc_message));
    m->track_id = t.id;
    m->sender = h.sender;
    m->seq = h.seq;
    m->flags = h.flags;
    m->channel = h.chan;
    m->modulation = (uint8_t)mod;
    m->corrected = (uint16_t)std::min(corrected, 65535);
    m->chip_rate = rate;
    m->frames = frames;
    m->ts_ns = now;
    if (h.flags & FC_FLAG_ENC) {
      if (!has_key || keys.chan != h.chan) {
        m->status = FC_STATUS_NO_KEY;
        m->len = std::min(len, FC_MAX_MESSAGE);
        std::memcpy(m->data, data, (size_t)m->len);
      } else {
        int n = fc::open(keys, h.sender, h.seq, data, len, m->data);
        if (n < 0) {
          m->status = FC_STATUS_AUTH_FAIL;
          m->len = 0;
        } else {
          m->status = FC_STATUS_DECRYPTED;
          m->len = n;
        }
      }
    } else {
      m->status = FC_STATUS_PLAIN;
      m->len = std::min(len, FC_MAX_MESSAGE);
      std::memcpy(m->data, data, (size_t)m->len);
    }
    queue.push_back(std::move(m));
    while (queue.size() > 64) queue.pop_front();
  }

  void gc() {
    for (auto it = seen_frames.begin(); it != seen_frames.end();)
      it = (now - it->second > 60000000000LL) ? seen_frames.erase(it) : std::next(it);
    for (auto it = seen_msgs.begin(); it != seen_msgs.end();)
      it = (now - it->second > 300000000000LL) ? seen_msgs.erase(it) : std::next(it);
    for (auto it = fountain.begin(); it != fountain.end();)
      it = (now - it->second.ts > 900000000000LL) ? fountain.erase(it) : std::next(it);
  }

  void sample_track(Track& t, int64_t ts, float v) {
    t.last_sample_ns = ts;
    // whole-frame mode watches a room brightening (shallow modulation); point lights go dark->bright
    float depth = cfg.mode == FC_RX_MODE_WHOLE_FRAME ? 0.04f : 0.25f;
    t.bin.push(ts, v, (float)cfg.min_contrast, depth,
               [&](int level, double dur_us) { push_run(t, level, dur_us); });
    if (t.bin.state) t.last_seen_on = ts;
    if (t.bin.edge_valid() && (focus < 0 || focus == t.id)) {
      std::vector<Frame> frames;
      double el = ((double)ts - t.bin.last_edge()) / 1000.0;
      t.autod.idle(t.bin.state, el, frames);
      for (auto& d : t.demods)
        if (d->rate() <= fps / 1.6) d->idle(t.bin.state, el, frames);
      for (auto& f : frames) on_frame(t, f);
      std::string morse;
      if (!t.bin.state && t.morse.idle(el, morse)) deliver_morse(t, morse);
    }
  }

  void process_frame(const uint8_t* y, int w, int h, int stride, int64_t ts) {
    now = ts;
    if (last_frame_ns && ts > last_frame_ns) {
      double inst = 1e9 / (double)(ts - last_frame_ns);
      if (inst > 1 && inst < 2000) fps += 0.05 * (inst - fps);
    }
    last_frame_ns = ts;

    if (cfg.mode == FC_RX_MODE_WHOLE_FRAME) {
      int rw = std::max(4, w * cfg.roi_percent / 100), rh = std::max(4, h * cfg.roi_percent / 100);
      int x0 = (w - rw) / 2, y0 = (h - rh) / 2;
      uint64_t sum = 0;
      int n = 0;
      for (int yy = y0; yy < y0 + rh; yy += 2)
        for (int xx = x0; xx < x0 + rw; xx += 2) {
          sum += y[(size_t)yy * stride + xx];
          n++;
        }
      Track* t = find(0);
      if (!t) t = make_track(w / 2.f, h / 2.f, false, 0);
      sample_track(*t, ts, n ? (float)sum / n : 0.f);
      return;
    }

    // --- detection on a max-pooled image: bright spots OR flickering spots ---
    int s = std::max(1, w / 320);
    int sw = w / s, sh = h / s;
    size_t npx = (size_t)sw * sh;
    if (prev_small.size() != npx) {
      prev_small.assign(npx, 0);
      act.assign(npx, 0);
    }
    small.assign(npx, 0);
    uint32_t hist[256] = {0};
    for (int by = 0; by < sh; by++) {
      for (int bx = 0; bx < sw; bx++) {
        uint8_t m = 0;
        for (int yy = 0; yy < s; yy++) {
          const uint8_t* row = y + (size_t)(by * s + yy) * stride + bx * s;
          for (int xx = 0; xx < s; xx++) m = std::max(m, row[xx]);
        }
        size_t i = (size_t)by * sw + bx;
        small[i] = m;
        hist[m]++;
        // flicker activity: recent frame-to-frame change, slowly decaying
        int d = std::abs((int)m - (int)prev_small[i]);
        int decayed = act[i] - (act[i] >> 4) - 1;
        act[i] = (uint8_t)std::max(d, std::max(0, decayed));
        prev_small[i] = m;
      }
    }
    uint64_t acc = 0, sum = 0;
    int p995 = 255;
    for (int i = 0; i < 256; i++) sum += (uint64_t)i * hist[i];
    for (int i = 0; i < 256; i++) {
      acc += hist[i];
      if (acc >= npx * 995 / 1000) {
        p995 = i;
        break;
      }
    }
    float mean = (float)sum / (float)npx;
    int thr = std::max({cfg.min_level, (int)mean + 24, p995 + 8});
    const int thr_flicker = 36;
    long max_area = cfg.max_blob_area > 0 ? cfg.max_blob_area : (long)w * h * 15 / 1000;
    struct Blob {
      float x, y;
      double wsum;
      int area;
      int flicker;
    };
    std::vector<Blob> blobs;
    {
      visited.assign(npx, 0);
      std::vector<int> stack;
      auto hit = [&](int i) { return small[i] >= thr || act[i] >= thr_flicker; };
      for (int i = 0; i < (int)npx && blobs.size() < 96; i++) {
        if (visited[i] || !hit(i)) continue;
        double wx = 0, wy = 0, wsum = 0;
        int area = 0, fl = 0;
        stack.clear();
        stack.push_back(i);
        visited[i] = 1;
        while (!stack.empty()) {
          int p = stack.back();
          stack.pop_back();
          int px = p % sw, py = p / sw;
          double wgt = 1.0 + small[p] + act[p];
          wx += wgt * px;
          wy += wgt * py;
          wsum += wgt;
          area++;
          fl = std::max(fl, (int)act[p]);
          for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++) {
              int nx = px + dx, ny = py + dy;
              if (nx < 0 || ny < 0 || nx >= sw || ny >= sh) continue;
              int q = ny * sw + nx;
              if (!visited[q] && hit(q)) {
                visited[q] = 1;
                stack.push_back(q);
              }
            }
        }
        if ((long)area * s * s > max_area) continue;  // street lights, moon, lit walls
        blobs.push_back({(float)(wx / wsum) * s + s * 0.5f, (float)(wy / wsum) * s + s * 0.5f, wsum, area, fl});
      }
    }
    // merge fragments of one light (bloom, lens flare split into pieces)
    float R = (float)cfg.track_radius;
    for (size_t i = 0; i < blobs.size(); i++) {
      for (size_t j = i + 1; j < blobs.size();) {
        float dx = blobs[i].x - blobs[j].x, dy = blobs[i].y - blobs[j].y;
        if (dx * dx + dy * dy < R * R) {
          double W = blobs[i].wsum + blobs[j].wsum;
          blobs[i].x = (float)((blobs[i].x * blobs[i].wsum + blobs[j].x * blobs[j].wsum) / W);
          blobs[i].y = (float)((blobs[i].y * blobs[i].wsum + blobs[j].y * blobs[j].wsum) / W);
          blobs[i].wsum = W;
          blobs[i].area += blobs[j].area;
          blobs[i].flicker = std::max(blobs[i].flicker, blobs[j].flicker);
          blobs.erase(blobs.begin() + (long)j);
        } else {
          j++;
        }
      }
    }

    // --- association (greedy nearest) ---
    std::vector<bool> used(blobs.size(), false);
    for (auto& t : tracks) {
      if (t->external) continue;
      int best = -1;
      float bd = R * R;
      for (size_t b = 0; b < blobs.size(); b++) {
        if (used[b]) continue;
        float dx = blobs[b].x - t->x, dy = blobs[b].y - t->y;
        float d = dx * dx + dy * dy;
        if (d < bd) {
          bd = d;
          best = (int)b;
        }
      }
      if (best >= 0) {
        used[best] = true;
        t->last_seen_on = ts;
        t->x += 0.5f * (blobs[best].x - t->x);
        t->y += 0.5f * (blobs[best].y - t->y);
      }
    }
    // new tracks: never next to an existing one; when full, a flickering newcomer
    // replaces a track that never blinked
    auto camera_tracks = [&]() {
      int n = 0;
      for (auto& t : tracks) n += !t->external;
      return n;
    };
    for (size_t b = 0; b < blobs.size(); b++) {
      if (used[b]) continue;
      bool near = false;
      for (auto& t : tracks) {
        if (t->external) continue;
        float dx = blobs[b].x - t->x, dy = blobs[b].y - t->y;
        if (dx * dx + dy * dy < 4 * R * R) near = true;
      }
      if (near) continue;
      if (camera_tracks() >= cfg.max_tracks) {
        if (blobs[b].flicker < thr_flicker) continue;
        auto victim = tracks.end();
        for (auto it = tracks.begin(); it != tracks.end(); ++it) {
          Track& t = **it;
          if (t.external || t.id == focus || t.edges > 2 || ts - t.created_ns < 2000000000LL) continue;
          if (victim == tracks.end() || t.created_ns < (*victim)->created_ns) victim = it;
        }
        if (victim == tracks.end()) continue;
        tracks.erase(victim);
      }
      make_track(blobs[b].x, blobs[b].y, false);
    }
    // merge tracks that drifted onto the same light: keep the more useful one
    for (size_t i = 0; i < tracks.size(); i++) {
      for (size_t j = i + 1; j < tracks.size();) {
        Track& a = *tracks[i];
        Track& c = *tracks[j];
        float dx = a.x - c.x, dy = a.y - c.y;
        if (a.external || c.external || dx * dx + dy * dy >= R * R) {
          j++;
          continue;
        }
        auto score = [&](const Track& t) {
          return (t.id == focus ? 1000000LL : 0) + t.frames_ok * 1000LL + t.edges * 10LL +
                 (ts - t.created_ns) / 1000000000LL;
        };
        if (score(c) > score(a)) std::swap(tracks[i], tracks[j]);
        tracks.erase(tracks.begin() + (long)j);
      }
    }

    // --- sampling + demodulation ---
    int r = std::max(cfg.sample_radius, s);
    for (auto& t : tracks) {
      if (t->external) continue;
      int cx = (int)std::lround(t->x), cy = (int)std::lround(t->y);
      uint8_t m = 0;
      for (int yy = std::max(0, cy - r); yy <= std::min(h - 1, cy + r); yy++) {
        const uint8_t* row = y + (size_t)yy * stride;
        for (int xx = std::max(0, cx - r); xx <= std::min(w - 1, cx + r); xx++) m = std::max(m, row[xx]);
      }
      sample_track(*t, ts, m);
    }

    // --- drop lost tracks ---
    int64_t lost = (int64_t)cfg.lost_ms * 1000000LL;
    tracks.erase(std::remove_if(tracks.begin(), tracks.end(),
                                [&](const std::unique_ptr<Track>& t) {
                                  return !t->external && ts - t->last_seen_on > lost;
                                }),
                 tracks.end());
    static thread_local int gc_count = 0;
    if (++gc_count % 600 == 0) gc();
  }
};

extern "C" {

void fc_rx_default_config(fc_rx_config* c) {
  c->mode = FC_RX_MODE_TRACK;
  c->max_tracks = 8;
  c->min_level = 48;
  c->min_contrast = 10;
  c->max_blob_area = 0;  // auto: 1.5% of the frame
  c->track_radius = 24;
  c->sample_radius = 5;
  c->lost_ms = 6000;
  c->roi_percent = 30;
}

fc_rx* fc_rx_create(const fc_rx_config* cfg) {
  auto* rx = new fc_rx();
  if (cfg) rx->cfg = *cfg;
  else fc_rx_default_config(&rx->cfg);
  rx->cfg.max_tracks = std::max(1, std::min(16, rx->cfg.max_tracks));
  rx->cfg.sample_radius = std::max(0, std::min(32, rx->cfg.sample_radius));
  rx->cfg.roi_percent = std::max(2, std::min(100, rx->cfg.roi_percent));
  return rx;
}

void fc_rx_destroy(fc_rx* rx) { delete rx; }

void fc_rx_reset(fc_rx* rx) {
  std::lock_guard<std::mutex> l(rx->mu);
  rx->tracks.clear();
  rx->queue.clear();
  rx->seen_frames.clear();
  rx->seen_msgs.clear();
  rx->fountain.clear();
  rx->last_frame_ns = 0;
}

void fc_rx_set_key(fc_rx* rx, const uint8_t* key) {
  std::lock_guard<std::mutex> l(rx->mu);
  rx->has_key = key != nullptr;
  if (key) derive_subkeys(key, rx->keys);
}

void fc_rx_set_rates(fc_rx* rx, const float* rates, int n) {
  std::lock_guard<std::mutex> l(rx->mu);
  if (!rates || n <= 0) return;
  rx->rates.assign(rates, rates + n);
  for (auto& t : rx->tracks)
    if (!t->external) {
      t->demods.clear();
      for (float r : rx->rates) t->demods.emplace_back(new Demod(r));
    }
}

void fc_rx_set_ext_rates(fc_rx* rx, const float* rates, int n) {
  std::lock_guard<std::mutex> l(rx->mu);
  if (!rates || n <= 0) return;
  rx->ext_rates.assign(rates, rates + n);
  for (auto& t : rx->tracks)
    if (t->external) {
      t->demods.clear();
      for (float r : rx->ext_rates) t->demods.emplace_back(new Demod(r));
    }
}

int fc_rx_process_frame(fc_rx* rx, const uint8_t* y, int w, int h, int stride, int64_t ts) {
  if (!rx || !y || w <= 0 || h <= 0 || stride < w) return FC_ERR_ARG;
  std::lock_guard<std::mutex> l(rx->mu);
  rx->process_frame(y, w, h, stride, ts);
  return (int)rx->queue.size();
}

int fc_rx_process_sample(fc_rx* rx, int id, float luma, int64_t ts) {
  if (!rx) return FC_ERR_ARG;
  std::lock_guard<std::mutex> l(rx->mu);
  rx->now = ts;
  Track* t = rx->find(id);
  if (!t) t = rx->make_track(0, 0, false, id);
  if (t->last_sample_ns && ts > t->last_sample_ns) {
    double inst = 1e9 / (double)(ts - t->last_sample_ns);
    if (inst > 1 && inst < 100000) rx->fps += 0.05 * (inst - rx->fps);
  }
  rx->sample_track(*t, ts, luma);
  return (int)rx->queue.size();
}

int fc_rx_push_runs(fc_rx* rx, int channel, const int32_t* runs, int n, int64_t ts) {
  if (!rx || !runs || channel < 0) return FC_ERR_ARG;
  std::lock_guard<std::mutex> l(rx->mu);
  rx->now = ts;
  int id = 1000 + channel;
  Track* t = rx->find(id);
  if (!t) t = rx->make_track(0, 0, true, id);
  for (int i = 0; i < n; i++) {
    int level = runs[i] > 0;
    double d = std::abs((double)runs[i]);
    if (level) t->last_seen_on = ts;
    t->bin.state = level;
    rx->push_run(*t, level, d);
  }
  return (int)rx->queue.size();
}

int fc_rx_get_tracks(fc_rx* rx, fc_track_info* out, int cap) {
  if (!rx || !out) return FC_ERR_ARG;
  std::lock_guard<std::mutex> l(rx->mu);
  int n = 0;
  for (auto& t : rx->tracks) {
    if (n >= cap) break;
    fc_track_info& i = out[n++];
    std::memset(&i, 0, sizeof i);
    i.id = t->id;
    i.x = t->x;
    i.y = t->y;
    i.level = t->bin.level;
    i.contrast = t->bin.hi - t->bin.lo;
    i.on = t->bin.state;
    i.frames_ok = t->frames_ok;
    i.chip_rate = t->lock_rate;
    i.modulation = t->lock_mod;
    i.sender = t->sender;
    i.has_sender = t->has_sender;
    i.last_on_ns = t->last_seen_on;
    i.syncs = t->autod.demod().syncs;
    if (t->autod.locked() && t->autod.demod().receiving()) {
      i.receiving = 1;
      i.progress = t->autod.demod().progress();
    }
    for (auto& d : t->demods) {
      i.syncs += d->syncs;
      if (d->receiving()) {
        i.receiving = 1;
        i.progress = std::max(i.progress, d->progress());
      }
    }
    std::strncpy(i.morse, t->morse.text().c_str(), sizeof i.morse - 1);
  }
  return n;
}

int fc_rx_poll_message(fc_rx* rx, fc_message* out) {
  if (!rx || !out) return 0;
  std::lock_guard<std::mutex> l(rx->mu);
  if (rx->queue.empty()) return 0;
  std::memcpy(out, rx->queue.front().get(), sizeof(fc_message));
  rx->queue.pop_front();
  return 1;
}

void fc_rx_focus(fc_rx* rx, int id) {
  std::lock_guard<std::mutex> l(rx->mu);
  rx->focus = id;
}

float fc_rx_fps(fc_rx* rx) {
  std::lock_guard<std::mutex> l(rx->mu);
  return (float)rx->fps;
}

}  // extern "C"
