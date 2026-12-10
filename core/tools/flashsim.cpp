// flashsim: Monte-Carlo link simulator. Prints frame success rate for a grid of
// chip rates / camera fps / frame drop rates, and can assert a minimum success
// rate (used as a CI regression gate).
//
// usage: flashsim [--trials N] [--min-success 0.9] [--fps 30,60] [--rates 5,10,15,20]
//                 [--drops 0,0.05] [--mod 0|1] [--jitter ms] [--noise s] [--amp a]
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <string>
#include <vector>

#include "sim.hpp"

static std::vector<double> list(const char* s) {
  std::vector<double> v;
  std::stringstream ss(s);
  std::string tok;
  while (std::getline(ss, tok, ',')) v.push_back(std::atof(tok.c_str()));
  return v;
}

int main(int argc, char** argv) {
  int trials = 20, mod = FC_MOD_MANCHESTER;
  double min_success = -1, jitter = 4, noise = 4, amp = 60, onlat = 8, offlat = 4;
  std::vector<double> fpss{30, 60}, rates{5, 8, 10, 15, 20, 25, 30}, drops{0, 0.03};
  for (int i = 1; i + 1 < argc; i += 2) {
    std::string a = argv[i];
    if (a == "--trials") trials = std::atoi(argv[i + 1]);
    else if (a == "--min-success") min_success = std::atof(argv[i + 1]);
    else if (a == "--fps") fpss = list(argv[i + 1]);
    else if (a == "--rates") rates = list(argv[i + 1]);
    else if (a == "--drops") drops = list(argv[i + 1]);
    else if (a == "--mod") mod = std::atoi(argv[i + 1]);
    else if (a == "--jitter") jitter = std::atof(argv[i + 1]);
    else if (a == "--noise") noise = std::atof(argv[i + 1]);
    else if (a == "--amp") amp = std::atof(argv[i + 1]);
    else if (a == "--onlat") onlat = std::atof(argv[i + 1]);
    else if (a == "--offlat") offlat = std::atof(argv[i + 1]);
  }
  const char* msg = "N47.1234 E011.5678 ALL OK";
  int worst_fail = 0;
  std::printf("%6s %6s %6s %8s %8s\n", "fps", "rate", "drop", "success", "bit/s");
  for (double fps : fpss)
    for (double rate : rates)
      for (double drop : drops) {
        if (rate > fps / 1.6) continue;
        int ok = 0;
        for (int t = 0; t < trials; t++) {
          fc_tx_params p{};
          p.modulation = (uint8_t)mod;
          p.sender_id = 1;
          p.seq = (uint8_t)t;
          p.fec_percent = 30;
          p.chip_rate = (float)rate;
          std::vector<int32_t> runs(fc_runs_capacity(64));
          int n = fc_build_message(&p, nullptr, nullptr, (const uint8_t*)msg, (int)std::strlen(msg),
                                   runs.data(), (int)runs.size());
          runs.resize(n);
          sim::Channel c;
          c.fps = fps;
          c.exposure_ms = 1000.0 / fps * 0.5;
          c.jitter_ms = jitter;
          c.noise = noise;
          c.amplitude = amp;
          c.drop_prob = drop;
          c.on_latency_ms = onlat;
          c.off_latency_ms = offlat;
          c.seed = (uint32_t)(t * 7919 + (int)rate * 31 + (int)fps);
          c.start_offset_ms = 50 + (t * 37) % 400;
          fc_rx* rx = fc_rx_create(nullptr);
          sim::run_samples(rx, 1, runs, c);
          auto* m = new fc_message;
          while (fc_rx_poll_message(rx, m))
            if (m->len == (int)std::strlen(msg) && !std::memcmp(m->data, msg, m->len)) ok++;
          delete m;
          fc_rx_destroy(rx);
        }
        double s = (double)ok / trials;
        std::printf("%6.0f %6.0f %6.2f %8.2f %8.1f\n", fps, rate, drop, s, rate / 2);
        if (min_success >= 0 && s < min_success) worst_fail++;
      }
  if (worst_fail) {
    std::printf("FAIL: %d configurations below %.2f success\n", worst_fail, min_success);
    return 1;
  }
  return 0;
}
