// Optical channel simulator: TX run schedule -> torch with latency/jitter ->
// camera exposure integration, noise, frame drops -> luma samples / frames.
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <random>
#include <vector>

#include "flashcom.h"

namespace sim {

// Portable RNG helpers: std::*_distribution output differs between standard
// libraries, which would make tests platform dependent.
struct Rng {
  explicit Rng(uint32_t seed) : g(seed) {}
  std::mt19937 g;
  double uniform() { return (g() + 0.5) / 4294967296.0; }
  double uniform(double a, double b) { return a + (b - a) * uniform(); }
  double normal(double sigma) {
    double u1 = uniform(), u2 = uniform();
    return sigma * std::sqrt(-2.0 * std::log(u1)) * std::cos(6.283185307179586 * u2);
  }
};

struct Channel {
  double fps = 60;
  double exposure_ms = 2;      // integration time per frame
  double on_latency_ms = 8;    // torch turn-on latency
  double off_latency_ms = 4;   // torch turn-off latency
  double jitter_ms = 2;        // uniform +- jitter on each edge
  double background = 12;      // luma when off
  double amplitude = 120;      // luma added when on
  double noise = 3;            // gaussian sigma
  double drop_prob = 0;        // probability a camera frame is lost
  double start_offset_ms = 137;
  uint32_t seed = 1;
};

// Light edges (absolute µs) after torch latency/jitter. Returns intervals [on_start, on_end).
inline std::vector<std::pair<double, double>> light_intervals(const std::vector<int32_t>& runs,
                                                              const Channel& c, Rng& rng) {
  auto jit = [&](Rng& r) { return r.uniform(-c.jitter_ms * 1000, c.jitter_ms * 1000); };
  std::vector<std::pair<double, double>> on;
  double t = c.start_offset_ms * 1000;
  double prev_end = 0;
  for (int32_t r : runs) {
    double d = std::abs((double)r);
    if (r > 0) {
      double s = t + c.on_latency_ms * 1000 + jit(rng);
      double e = t + d + c.off_latency_ms * 1000 + jit(rng);
      s = std::max(s, prev_end);
      if (e > s) on.emplace_back(s, e), prev_end = e;
    }
    t += d;
  }
  return on;
}

inline double total_us(const std::vector<int32_t>& runs, const Channel& c) {
  double t = c.start_offset_ms * 1000;
  for (int32_t r : runs) t += std::abs((double)r);
  return t + 500000;
}

// fraction of [a,b) covered by intervals (intervals sorted)
inline double coverage(const std::vector<std::pair<double, double>>& on, size_t& hint, double a, double b) {
  while (hint < on.size() && on[hint].second <= a) hint++;
  double cov = 0;
  for (size_t i = hint; i < on.size() && on[i].first < b; i++)
    cov += std::max(0.0, std::min(b, on[i].second) - std::max(a, on[i].first));
  return cov / (b - a);
}

// Feed a single-track photometer stream into rx. Returns number of samples.
inline int run_samples(fc_rx* rx, int track, const std::vector<int32_t>& runs, const Channel& c) {
  Rng rng(c.seed);
  auto on = light_intervals(runs, c, rng);
  double end = total_us(runs, c);
  double period = 1e6 / c.fps;
  size_t hint = 0;
  int n = 0;
  for (double t = 0; t < end; t += period) {
    double a = t, b = t + c.exposure_ms * 1000;
    double v = c.background + c.amplitude * coverage(on, hint, a, b) + rng.normal(c.noise);
    if (rng.uniform() < c.drop_prob) continue;
    v = std::max(0.0, std::min(255.0, v));
    fc_rx_process_sample(rx, track, (float)v, (int64_t)(t * 1000) + 1000000000LL);
    n++;
  }
  return n;
}

struct Emitter {
  std::vector<int32_t> runs;
  float x, y;           // position in frame
  Channel ch;
  double sigma = 1.5;   // spot size (px); large = blooming close light
  double wobble = 0;    // per-frame random displacement (hand shake), px
  bool always_on = false;  // static lamp
};

// Render frames with several point lights; feed rx->process_frame.
inline int run_frames(fc_rx* rx, std::vector<Emitter>& em, int w, int h, const Channel& cam) {
  Rng rng(cam.seed);
  std::vector<std::vector<std::pair<double, double>>> ons;
  std::vector<size_t> hints(em.size(), 0);
  double end = 0;
  for (auto& e : em) {
    Rng r2(e.ch.seed);
    ons.push_back(light_intervals(e.runs, e.ch, r2));
    if (!e.always_on) end = std::max(end, total_us(e.runs, e.ch));
  }
  std::vector<uint8_t> img((size_t)w * h);
  double period = 1e6 / cam.fps;
  int n = 0;
  for (double t = 0; t < end; t += period) {
    if (rng.uniform() < cam.drop_prob) continue;
    for (auto& p : img) p = (uint8_t)std::max(0.0, std::min(255.0, cam.background + rng.normal(cam.noise)));
    for (size_t k = 0; k < em.size(); k++) {
      double cov = em[k].always_on ? 1.0 : coverage(ons[k], hints[k], t, t + cam.exposure_ms * 1000);
      double ox = em[k].wobble * (rng.uniform() * 2 - 1), oy = em[k].wobble * (rng.uniform() * 2 - 1);
      if (cov <= 0) continue;
      int rad = (int)std::ceil(em[k].sigma * 3);
      for (int dy = -rad; dy <= rad; dy++)
        for (int dx = -rad; dx <= rad; dx++) {
          int x = (int)(em[k].x + ox) + dx, y = (int)(em[k].y + oy) + dy;
          if (x < 0 || y < 0 || x >= w || y >= h) continue;
          double g = std::exp(-(dx * dx + dy * dy) / (2 * em[k].sigma * em[k].sigma));
          double v = img[(size_t)y * w + x] + em[k].ch.amplitude * cov * g;
          img[(size_t)y * w + x] = (uint8_t)std::min(255.0, v);
        }
    }
    fc_rx_process_frame(rx, img.data(), w, h, w, (int64_t)(t * 1000) + 1000000000LL);
    n++;
  }
  return n;
}

}  // namespace sim
