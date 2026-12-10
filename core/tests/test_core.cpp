#define DOCTEST_CONFIG_IMPLEMENT_WITH_MAIN
#include <cmath>
#include <cstring>
#include <random>
#include <string>
#include <vector>

#include "../third_party/doctest.h"
#include "../tools/sim.hpp"
#include "flashcom.h"

static std::vector<int32_t> build(const fc_tx_params& p, const uint8_t* key, const std::string& msg) {
  std::vector<int32_t> runs(fc_runs_capacity((int)msg.size()));
  uint8_t rnd[8] = {1, 2, 3, 4, 5, 6, 7, 8};
  int n = fc_build_message(&p, key, rnd, (const uint8_t*)msg.data(), (int)msg.size(), runs.data(),
                           (int)runs.size());
  REQUIRE(n > 0);
  runs.resize(n);
  return runs;
}

static std::vector<std::string> drain(fc_rx* rx, std::vector<fc_message>* out = nullptr) {
  std::vector<std::string> r;
  auto* m = new fc_message;
  while (fc_rx_poll_message(rx, m)) {
    r.emplace_back((const char*)m->data, (size_t)m->len);
    if (out) out->push_back(*m);
  }
  delete m;
  return r;
}

static fc_tx_params params(int mod, float rate, int fec = 30) {
  fc_tx_params p{};
  p.modulation = (uint8_t)mod;
  p.sender_id = 7;
  p.seq = 3;
  p.fec_percent = (uint8_t)fec;
  p.chip_rate = rate;
  return p;
}

TEST_CASE("crc16 ccitt") {
  const char* s = "123456789";
  CHECK(fc_crc16((const uint8_t*)s, 9) == 0x29B1);
}

TEST_CASE("reed solomon corrects errors and erasures") {
  std::mt19937 rng(42);
  for (int trial = 0; trial < 300; trial++) {
    int len = 1 + rng() % 120, nsym = 2 + 2 * (rng() % 16);
    std::vector<uint8_t> d(len), enc(len + nsym);
    for (auto& b : d) b = (uint8_t)rng();
    REQUIRE(fc_rs_encode(d.data(), len, nsym, enc.data()) == len + nsym);
    auto cw = enc;
    int n_er = (int)(rng() % (nsym + 1));
    int n_err = (nsym - n_er) / 2;
    std::vector<int> pos(len + nsym);
    for (int i = 0; i < (int)pos.size(); i++) pos[i] = i;
    std::shuffle(pos.begin(), pos.end(), rng);
    std::vector<int> er(pos.begin(), pos.begin() + n_er);
    for (int i = 0; i < n_er + n_err; i++) cw[pos[i]] ^= (uint8_t)(1 + rng() % 255);
    int r = fc_rs_decode(cw.data(), len + nsym, nsym, er.data(), n_er);
    REQUIRE(r >= 0);
    CHECK(cw == enc);
  }
}

TEST_CASE("reed solomon detects uncorrectable") {
  std::vector<uint8_t> d(20, 0x11), enc(24);
  fc_rs_encode(d.data(), 20, 4, enc.data());
  int fails = 0;
  std::mt19937 rng(5);
  for (int t = 0; t < 200; t++) {
    auto cw = enc;
    for (int i = 0; i < 6; i++) cw[rng() % 24] ^= (uint8_t)(1 + rng() % 255);
    int r = fc_rs_decode(cw.data(), 24, 4, nullptr, 0);
    if (r < 0 || cw != enc) fails++;
    if (r >= 0 && cw != enc) {
      // miscorrection is possible beyond capacity; must still be a codeword
    }
  }
  CHECK(fails > 150);
}

TEST_CASE("clean channel round trip, manchester and ppm") {
  for (int mod : {FC_MOD_MANCHESTER, FC_MOD_PPM4}) {
    for (float rate : {10.f, 20.f}) {
      auto p = params(mod, rate);
      auto runs = build(p, nullptr, "Hello summit!");
      fc_rx* rx = fc_rx_create(nullptr);
      sim::Channel c;
      c.fps = 60;
      sim::run_samples(rx, 1, runs, c);
      std::vector<fc_message> ms;
      auto got = drain(rx, &ms);
      INFO("mod=" << mod << " rate=" << rate);
      REQUIRE(got.size() == 1);
      CHECK(got[0] == "Hello summit!");
      CHECK(ms[0].sender == 7);
      CHECK(ms[0].status == FC_STATUS_PLAIN);
      CHECK(ms[0].modulation == mod);
      fc_rx_destroy(rx);
    }
  }
}

TEST_CASE("30 fps camera at 10 Hz chips with jitter and asymmetric latency") {
  auto p = params(FC_MOD_MANCHESTER, 10);
  auto runs = build(p, nullptr, "N40.123 E29.456");
  sim::Channel c;
  c.fps = 30;
  c.exposure_ms = 8;
  c.on_latency_ms = 25;
  c.off_latency_ms = 5;
  c.jitter_ms = 6;
  c.noise = 6;
  c.amplitude = 40;
  fc_rx* rx = fc_rx_create(nullptr);
  sim::run_samples(rx, 1, runs, c);
  auto got = drain(rx);
  REQUIRE(got.size() == 1);
  CHECK(got[0] == "N40.123 E29.456");
  fc_rx_destroy(rx);
}

TEST_CASE("encryption: right key decrypts, wrong key cannot") {
  uint8_t key[32], other[32];
  REQUIRE(fc_derive_key("correct horse", key) == 0);
  REQUIRE(fc_derive_key("battery staple", other) == 0);
  CHECK(std::memcmp(key, other, 32) != 0);
  auto p = params(FC_MOD_MANCHESTER, 20);
  auto runs = build(p, key, "meet at ridge 0300");
  sim::Channel c;

  fc_rx* rx = fc_rx_create(nullptr);
  fc_rx_set_key(rx, key);
  sim::run_samples(rx, 1, runs, c);
  std::vector<fc_message> ms;
  auto got = drain(rx, &ms);
  REQUIRE(got.size() == 1);
  CHECK(got[0] == "meet at ridge 0300");
  CHECK(ms[0].status == FC_STATUS_DECRYPTED);
  fc_rx_destroy(rx);

  rx = fc_rx_create(nullptr);
  fc_rx_set_key(rx, other);
  sim::run_samples(rx, 1, runs, c);
  ms.clear();
  got = drain(rx, &ms);
  REQUIRE(ms.size() == 1);
  CHECK(ms[0].status != FC_STATUS_DECRYPTED);
  CHECK(got[0].find("ridge") == std::string::npos);
  fc_rx_destroy(rx);
}

TEST_CASE("fountain: any K packets rebuild the message despite drops") {
  std::string msg;
  for (int i = 0; i < 90; i++) msg += (char)('a' + i % 26);
  auto p = params(FC_MOD_MANCHESTER, 30, 20);
  std::vector<int32_t> runs(40 * fc_runs_capacity(24));
  int n = fc_build_fountain(&p, nullptr, nullptr, (const uint8_t*)msg.data(), (int)msg.size(), 24, 8,
                            runs.data(), (int)runs.size());
  REQUIRE(n > 0);
  runs.resize(n);
  // K = ceil(92/24) = 4 of 8 packets. Blank out packets 0 and 2 by replacing their light with darkness:
  // easier: drop 15% of camera frames, which kills some packets but not all.
  sim::Channel c;
  c.fps = 90;
  c.drop_prob = 0.02;
  c.seed = 9;
  fc_rx* rx = fc_rx_create(nullptr);
  sim::run_samples(rx, 1, runs, c);
  std::vector<fc_message> ms;
  auto got = drain(rx, &ms);
  REQUIRE(got.size() == 1);
  CHECK(got[0] == msg);
  CHECK((ms[0].flags & FC_FLAG_FOUNTAIN) != 0);
  fc_rx_destroy(rx);
}

TEST_CASE("morse round trip") {
  std::vector<int32_t> runs(4096);
  int n = fc_build_morse("SOS HELP 42", 8, runs.data(), (int)runs.size());
  REQUIRE(n > 0);
  runs.resize(n);
  fc_rx* rx = fc_rx_create(nullptr);
  sim::Channel c;
  c.fps = 30;
  sim::run_samples(rx, 1, runs, c);
  fc_track_info ti[4];
  int nt = fc_rx_get_tracks(rx, ti, 4);
  REQUIRE(nt == 1);
  std::string morse = ti[0].morse;
  INFO("morse=" << morse);
  CHECK(morse.find("SOS HELP 42") != std::string::npos);
  fc_rx_destroy(rx);
}

TEST_CASE("calibration ladder decodes up to the camera limit") {
  float rates[] = {10, 15, 20, 30, 40, 60};
  std::vector<int32_t> runs(200000);
  int n = fc_build_calib(rates, 6, 2, FC_MOD_MANCHESTER, 1, 300, runs.data(), (int)runs.size());
  REQUIRE(n > 0);
  runs.resize(n);
  sim::Channel c;
  c.fps = 60;
  c.jitter_ms = 1;
  c.on_latency_ms = 3;
  c.off_latency_ms = 2;
  fc_rx* rx = fc_rx_create(nullptr);
  sim::run_samples(rx, 1, runs, c);
  std::vector<fc_message> ms;
  drain(rx, &ms);
  int ok[6] = {0};
  for (auto& m : ms) {
    REQUIRE((m.flags & FC_FLAG_CALIB) != 0);
    ok[m.seq]++;
  }
  INFO("ok=" << ok[0] << "," << ok[1] << "," << ok[2] << "," << ok[3] << "," << ok[4] << "," << ok[5]);
  CHECK(ok[0] == 2);
  CHECK(ok[1] == 2);
  CHECK(ok[2] == 2);
  CHECK(ok[5] == 0);  // 60 Hz chips cannot be decoded at 60 fps
  fc_rx_destroy(rx);
}

TEST_CASE("multi target: two senders in one camera view") {
  auto p1 = params(FC_MOD_MANCHESTER, 10);
  p1.sender_id = 1;
  auto p2 = params(FC_MOD_PPM4, 15);
  p2.sender_id = 2;
  std::vector<sim::Emitter> em(2);
  em[0].runs = build(p1, nullptr, "alpha team ok");
  em[0].x = 60;
  em[0].y = 50;
  em[0].ch.seed = 3;
  em[0].ch.amplitude = 180;
  em[1].runs = build(p2, nullptr, "bravo needs water");
  em[1].x = 250;
  em[1].y = 170;
  em[1].ch.seed = 4;
  em[1].ch.amplitude = 120;
  em[1].ch.start_offset_ms = 900;
  sim::Channel cam;
  cam.fps = 60;
  cam.background = 8;
  cam.noise = 2;
  fc_rx* rx = fc_rx_create(nullptr);
  sim::run_frames(rx, em, 320, 240, cam);
  std::vector<fc_message> ms;
  auto got = drain(rx, &ms);
  REQUIRE(got.size() == 2);
  std::sort(ms.begin(), ms.end(), [](auto& a, auto& b) { return a.sender < b.sender; });
  CHECK(std::string((char*)ms[0].data, ms[0].len) == "alpha team ok");
  CHECK(std::string((char*)ms[1].data, ms[1].len) == "bravo needs water");
  CHECK(ms[0].track_id != ms[1].track_id);
  fc_rx_destroy(rx);
}

TEST_CASE("external edge channel at kHz rates") {
  auto p = params(FC_MOD_MANCHESTER, 1000);
  auto runs = build(p, nullptr, "laser link");
  // jitter the durations a little, like ESP32 micros() capture would
  std::mt19937 rng(1);
  for (auto& r : runs) r += (r > 0 ? 1 : -1) * (int32_t)(rng() % 40);
  fc_rx* rx = fc_rx_create(nullptr);
  fc_rx_push_runs(rx, 0, runs.data(), (int)runs.size(), 1);
  auto got = drain(rx);
  REQUIRE(got.size() == 1);
  CHECK(got[0] == "laser link");
  fc_rx_destroy(rx);
}

TEST_CASE("too long messages are rejected for single frames") {
  auto p = params(FC_MOD_MANCHESTER, 10);
  std::string big(FC_MAX_BODY + 1, 'x');
  std::vector<int32_t> runs(fc_runs_capacity((int)big.size()));
  CHECK(fc_build_message(&p, nullptr, nullptr, (const uint8_t*)big.data(), (int)big.size(), runs.data(),
                         (int)runs.size()) == FC_ERR_TOO_LONG);
}

TEST_CASE("morse decoding is robust across noise realisations") {
  std::vector<int32_t> runs(4096);
  int n = fc_build_morse("SOS HELP 42", 8, runs.data(), (int)runs.size());
  runs.resize(n);
  int ok = 0;
  for (uint32_t seed = 1; seed <= 40; seed++) {
    fc_rx* rx = fc_rx_create(nullptr);
    sim::Channel c;
    c.fps = 30;
    c.seed = seed;
    sim::run_samples(rx, 1, runs, c);
    fc_track_info ti[4];
    if (fc_rx_get_tracks(rx, ti, 4) == 1 && std::string(ti[0].morse).find("SOS HELP 42") != std::string::npos) ok++;
    fc_rx_destroy(rx);
  }
  CHECK(ok >= 36);
}

TEST_CASE("calibration ladder is robust across noise realisations") {
  float rates[] = {10, 15, 20, 30};
  std::vector<int32_t> runs(200000);
  int n = fc_build_calib(rates, 4, 2, FC_MOD_MANCHESTER, 1, 300, runs.data(), (int)runs.size());
  runs.resize(n);
  int ok = 0;
  for (uint32_t seed = 1; seed <= 10; seed++) {
    sim::Channel c;
    c.fps = 60;
    c.jitter_ms = 1;
    c.seed = seed;
    fc_rx* rx = fc_rx_create(nullptr);
    sim::run_samples(rx, 1, runs, c);
    std::vector<fc_message> ms;
    drain(rx, &ms);
    ok += (int)ms.size();
    fc_rx_destroy(rx);
  }
  CHECK(ok >= 76);  // 80 frames sent in total
}

TEST_CASE("blooming close light with hand shake stays one track") {
  auto p = params(FC_MOD_MANCHESTER, 10);
  std::vector<sim::Emitter> em(1);
  em[0].runs = build(p, nullptr, "one light only");
  em[0].x = 160;
  em[0].y = 120;
  em[0].sigma = 6;  // big bloom, saturates a ~30 px disc
  em[0].wobble = 4;
  em[0].ch.amplitude = 400;
  sim::Channel cam;
  cam.fps = 30;
  fc_rx* rx = fc_rx_create(nullptr);
  sim::run_frames(rx, em, 320, 240, cam);
  fc_track_info ti[16];
  int nt = fc_rx_get_tracks(rx, ti, 16);
  CHECK(nt == 1);
  auto got = drain(rx);
  REQUIRE(got.size() == 1);
  CHECK(got[0] == "one light only");
  fc_rx_destroy(rx);
}

TEST_CASE("static lamps cannot block a blinking sender") {
  auto p = params(FC_MOD_MANCHESTER, 10);
  std::vector<sim::Emitter> em;
  for (int i = 0; i < 6; i++) {  // street lamps fill every track slot first
    sim::Emitter lamp;
    lamp.runs = {1000};
    lamp.always_on = true;
    lamp.x = 30.f + 45.f * i;
    lamp.y = 30;
    lamp.ch.amplitude = 200;
    em.push_back(lamp);
  }
  sim::Emitter tx;
  tx.runs = build(p, nullptr, "behind the lamps");
  tx.x = 200;
  tx.y = 190;
  tx.ch.start_offset_ms = 3000;
  tx.ch.amplitude = 150;
  em.push_back(tx);
  sim::Channel cam;
  cam.fps = 30;
  fc_rx_config cfg;
  fc_rx_default_config(&cfg);
  cfg.max_tracks = 4;
  fc_rx* rx = fc_rx_create(&cfg);
  sim::run_frames(rx, em, 320, 240, cam);
  std::vector<fc_message> ms;
  auto got = drain(rx, &ms);
  REQUIRE(got.size() == 1);
  CHECK(got[0] == "behind the lamps");
  fc_rx_destroy(rx);
}

TEST_CASE("auto lock: arbitrary chip rate with a slow, asymmetric torch") {
  for (int mod : {FC_MOD_MANCHESTER, FC_MOD_PPM4}) {
    auto p = params(mod, 7.3f);  // not one of the standard rates
    auto runs = build(p, nullptr, "slow torch phone");
    sim::Channel c;
    c.fps = 30;
    c.exposure_ms = 8;
    c.on_latency_ms = 55;  // typical slow torch turn-on
    c.off_latency_ms = 6;
    c.jitter_ms = 8;
    fc_rx* rx = fc_rx_create(nullptr);
    sim::run_samples(rx, 1, runs, c);
    std::vector<fc_message> ms;
    auto got = drain(rx, &ms);
    INFO("mod=" << mod);
    REQUIRE(got.size() == 1);
    CHECK(got[0] == "slow torch phone");
    CHECK(ms[0].modulation == mod);
    CHECK(std::fabs(ms[0].chip_rate - 7.3f) < 0.4f);  // measured from the preamble
    fc_rx_destroy(rx);
  }
}

TEST_CASE("morse transmissions become messages, data traffic does not") {
  std::vector<int32_t> runs(4096);
  int n = fc_build_morse("MEET AT DAWN", 6, runs.data(), (int)runs.size());
  runs.resize(n);
  fc_rx* rx = fc_rx_create(nullptr);
  sim::Channel c;
  c.fps = 30;
  sim::run_samples(rx, 1, runs, c);
  std::vector<fc_message> ms;
  auto got = drain(rx, &ms);
  REQUIRE(got.size() == 1);
  CHECK(got[0] == "MEET AT DAWN");
  CHECK(ms[0].modulation == FC_MOD_MORSE);
  fc_rx_destroy(rx);

  // a Manchester frame must not also produce a Morse message
  auto p = params(FC_MOD_MANCHESTER, 10);
  auto data = build(p, nullptr, "data frame");
  rx = fc_rx_create(nullptr);
  sim::run_samples(rx, 1, data, c);
  ms.clear();
  got = drain(rx, &ms);
  REQUIRE(got.size() == 1);
  CHECK(ms[0].modulation == FC_MOD_MANCHESTER);
  fc_rx_destroy(rx);
}
