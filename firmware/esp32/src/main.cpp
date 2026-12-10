// FlashCom ESP32 firmware: external light transmitter (laser diode / high power
// LED through a transistor) and photodiode receiver, controlled by the phone over
// Wi-Fi (WebSocket, own access point) or USB serial. All coding/decoding runs on
// the phone; this firmware only plays µs schedules and timestamps light edges.
//
// Line protocol (same on serial and WebSocket, '\n' terminated):
//   PING                      -> PONG flashcom-esp32 <version>
//   PLAY <loop> <gapMs> <d,d,...>  signed µs runs (+on, -off) -> OK, later DONE
//   STOP                      -> OK
//   RX <0|1>                  enable edge streaming: device sends "E <d,d,...>"
//   PIN <tx> <rx>             change GPIOs -> OK
//   INV <0|1>                 invert TX output (active low drivers) -> OK
#include <Arduino.h>
#include <WebSocketsServer.h>
#include <WiFi.h>
#include <esp_timer.h>

#define FW_VERSION "1.0"

static int txPin = 4;   // to MOSFET / NPN gate driving the laser or LED
static int rxPin = 5;   // from photodiode comparator / TIA (digital)
static bool txInvert = false;

static const char* AP_PASS = "flashcom";  // change before deployment
static WebSocketsServer ws(81);

// ---------------- transmitter ----------------
static const int MAX_RUNS = 8192;
static int32_t runs[MAX_RUNS];
static volatile int nRuns = 0;
static volatile bool playLoop = false;
static volatile uint32_t loopGapMs = 0;
static volatile bool playing = false;
static volatile bool stopReq = false;
static volatile bool donePending = false;
static esp_timer_handle_t txTimer = nullptr;
static int txIdx = 0;
static uint64_t txDeadline = 0;

static inline void light(bool on) { digitalWrite(txPin, (on ^ txInvert) ? HIGH : LOW); }

static void scheduleAt(uint64_t deadline) {
  int64_t d = (int64_t)(deadline - (uint64_t)esp_timer_get_time());
  esp_timer_start_once(txTimer, d > 1 ? (uint64_t)d : 1);
}

// esp_timer callback: one step per run, absolute deadlines so latency never accumulates.
static void txStep(void*) {
  if (stopReq) {
    light(false);
    playing = false;
    stopReq = false;
    donePending = true;
    return;
  }
  if (txIdx >= nRuns) {
    light(false);
    if (!playLoop) {
      playing = false;
      donePending = true;
      return;
    }
    txIdx = 0;
    txDeadline += (uint64_t)loopGapMs * 1000;
    scheduleAt(txDeadline);
    return;
  }
  int32_t r = runs[txIdx++];
  light(r > 0);
  txDeadline += (uint64_t)abs(r);
  scheduleAt(txDeadline);
}

static void startPlay() {
  esp_timer_stop(txTimer);
  stopReq = false;
  txIdx = 0;
  playing = true;
  txDeadline = esp_timer_get_time() + 2000;
  scheduleAt(txDeadline);
}

// ---------------- receiver ----------------
static const int EDGE_BUF = 1024;
static volatile uint32_t edgeT[EDGE_BUF];
static volatile uint8_t edgeL[EDGE_BUF];
static volatile uint32_t edgeHead = 0;
static uint32_t edgeTail = 0;
static bool rxEnabled = false;
static uint32_t lastEdgeUs = 0;
static int lastLevel = 0;
static bool idleFlushed = false;

static void IRAM_ATTR onEdge() {
  uint32_t h = edgeHead;
  edgeT[h % EDGE_BUF] = (uint32_t)esp_timer_get_time();
  edgeL[h % EDGE_BUF] = (uint8_t)digitalRead(rxPin);
  edgeHead = h + 1;
}

// ---------------- I/O ----------------
static String out;
static int wsClient = -1;

static void reply(const String& s, int client) {
  if (client >= 0) {
    String m = s;
    ws.sendTXT((uint8_t)client, m);
  } else {
    Serial.println(s);
  }
}

static void broadcast(const String& s) {
  Serial.println(s);
  if (wsClient >= 0) {
    String m = s;
    ws.broadcastTXT(m);
  }
}

static void handleLine(String line, int client) {
  line.trim();
  if (line.isEmpty()) return;
  if (line == "PING") {
    reply(String("PONG flashcom-esp32 ") + FW_VERSION, client);
  } else if (line.startsWith("PLAY ")) {
    esp_timer_stop(txTimer);
    playing = false;
    light(false);
    int p1 = line.indexOf(' ', 5);
    int p2 = line.indexOf(' ', p1 + 1);
    if (p1 < 0 || p2 < 0) {
      reply("ERR syntax", client);
      return;
    }
    playLoop = line.substring(5, p1).toInt() != 0;
    loopGapMs = (uint32_t)line.substring(p1 + 1, p2).toInt();
    int n = 0;
    const char* s = line.c_str() + p2 + 1;
    while (*s && n < MAX_RUNS) {
      char* end;
      long v = strtol(s, &end, 10);
      if (end == s) break;
      if (v != 0) runs[n++] = (int32_t)v;
      s = (*end == ',') ? end + 1 : end;
    }
    nRuns = n;
    reply(n ? "OK" : "ERR empty", client);
    if (n) startPlay();
  } else if (line == "STOP") {
    esp_timer_stop(txTimer);
    light(false);
    if (playing) donePending = true;
    playing = false;
    reply("OK", client);
  } else if (line.startsWith("RX ")) {
    rxEnabled = line.substring(3).toInt() != 0;
    edgeTail = edgeHead;
    lastEdgeUs = (uint32_t)esp_timer_get_time();
    lastLevel = digitalRead(rxPin);
    reply("OK", client);
  } else if (line.startsWith("PIN ")) {
    int sp = line.indexOf(' ', 4);
    detachInterrupt(digitalPinToInterrupt(rxPin));
    txPin = line.substring(4, sp).toInt();
    rxPin = line.substring(sp + 1).toInt();
    pinMode(txPin, OUTPUT);
    light(false);
    pinMode(rxPin, INPUT);
    attachInterrupt(digitalPinToInterrupt(rxPin), onEdge, CHANGE);
    reply("OK", client);
  } else if (line.startsWith("INV ")) {
    txInvert = line.substring(4).toInt() != 0;
    light(false);
    reply("OK", client);
  } else {
    reply("ERR unknown", client);
  }
}

static void onWs(uint8_t num, WStype_t type, uint8_t* payload, size_t len) {
  if (type == WStype_CONNECTED) wsClient = num;
  if (type == WStype_DISCONNECTED && wsClient == num) wsClient = -1;
  if (type == WStype_TEXT) {
    String s((const char*)payload, len);
    int start = 0;
    while (start < (int)s.length()) {
      int nl = s.indexOf('\n', start);
      if (nl < 0) nl = s.length();
      handleLine(s.substring(start, nl), num);
      start = nl + 1;
    }
  }
}

static void pumpEdges() {
  if (!rxEnabled) return;
  uint32_t now = (uint32_t)esp_timer_get_time();
  String batch;
  int count = 0;
  while (edgeTail != edgeHead && count < 96) {
    uint32_t t = edgeT[edgeTail % EDGE_BUF];
    uint8_t l = edgeL[edgeTail % EDGE_BUF];
    edgeTail++;
    if (l == lastLevel) continue;  // bounce / missed edge
    int32_t d = (int32_t)(t - lastEdgeUs);
    batch += String(lastLevel ? d : -d);
    batch += ',';
    lastEdgeUs = t;
    lastLevel = l;
    idleFlushed = false;
    count++;
  }
  // report long idle so the phone can finish a frame
  if (!idleFlushed && now - lastEdgeUs > 300000) {
    int32_t d = (int32_t)(now - lastEdgeUs);
    batch += String(lastLevel ? d : -d);
    batch += ',';
    lastEdgeUs = now;
    idleFlushed = true;
  }
  if (batch.length()) broadcast("E " + batch);
}

void setup() {
  Serial.setRxBufferSize(65536);
  Serial.begin(921600);
  pinMode(txPin, OUTPUT);
  light(false);
  pinMode(rxPin, INPUT);
  attachInterrupt(digitalPinToInterrupt(rxPin), onEdge, CHANGE);

  uint8_t mac[6];
  WiFi.macAddress(mac);
  char ssid[32];
  snprintf(ssid, sizeof ssid, "FlashCom-%02X%02X", mac[4], mac[5]);
  WiFi.mode(WIFI_AP);
  WiFi.softAP(ssid, AP_PASS);
  ws.begin();
  ws.onEvent(onWs);

  esp_timer_create_args_t targs = {};
  targs.callback = txStep;
  targs.name = "flashcom-tx";
  esp_timer_create(&targs, &txTimer);
  Serial.printf("FlashCom ESP32 %s ready. AP %s / %s, ws://%s:81\n", FW_VERSION, ssid, AP_PASS,
                WiFi.softAPIP().toString().c_str());
}

void loop() {
  ws.loop();
  static String serialLine;
  while (Serial.available()) {
    char c = (char)Serial.read();
    if (c == '\n') {
      handleLine(serialLine, -1);
      serialLine = "";
    } else if (serialLine.length() < 65000) {
      serialLine += c;
    }
  }
  if (donePending) {
    donePending = false;
    broadcast("DONE");
  }
  static uint32_t lastPump = 0;
  if (millis() - lastPump >= 20) {
    lastPump = millis();
    pumpEdges();
  }
}
