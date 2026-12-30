#include <WiFi.h>
#include <WiFiUdp.h>
#include <BLE.h>
#include <Preferences.h>
#include "ble_pairing.h"
#include "microphone.h"
#include "plan_runner.h"
#include "wav_download.h"
#include "voice_upload.h"
#include "cloud_pair.h"
#include "toy_face.h"
CloudPair cloudPair;
uint32_t cloudEpoch = 0, cloudPress = 0;

#if __has_include("wifi_local.h")
#include "wifi_local.h"
#else
#include "wifi_example.h"
#endif
struct ToyNetwork {char ssid[33]; char password[65];};
static ToyNetwork network{};
constexpr uint16_t discoveryPort = 4210;

constexpr int buttonPin = 4;
constexpr int rgbLedPin = 48;
constexpr unsigned long debounceMs = 25;
constexpr unsigned long stopHoldMs = 700;
constexpr unsigned long heartbeatMs = 2000;
constexpr size_t commandCapacity = 512;
constexpr char buttonPlanKey[] = "button-v1";

struct CommandLine {
  char text[commandCapacity] = {};
  size_t length = 0;
  bool overflow = false;
  unsigned long lastByte = 0;
};

struct UdpPeer {
  IPAddress address;
  uint16_t port = 0;
};

WiFiUDP udp;
UdpPeer commandPeer;
UdpPeer planPeer;
UdpPeer eventPeer;
BLEStream bleSerial(4096);
PlanRunner runner(rgbLedPin);
ToyMicrophone microphone;
WavDownload wavDownload(microphone);
VoiceUpload voice;
bool waitingReply = false;
bool bleDialog = false;
unsigned long waitSince = 0;
Preferences storage;
PlanRunner::Plan buttonPlan;
bool storageReady = false;
int lastReading = HIGH;
int stableReading = HIGH;
unsigned long readingChangedAt = 0;
unsigned long pressedAt = 0;
bool holdHandled = false;
bool startOnRelease = false;
bool stopMicOnRelease = false;
uint32_t pairRequestOnPress = 0;
unsigned long lastHeartbeatAt = 0;
unsigned long presses = 0;
bool wasConnected = false;
std::atomic<bool> wifiLost{false};

IPAddress boundIp;
bool legacyUdp = false;
bool cryptoReady = false;
unsigned long legacySince = 0;
bool legacyAllowed();
int activePlanId = 0;
CommandLine bleCommand;
CommandLine usbCommand;
SET_LOOP_TASK_STACK_SIZE(16384);

void sendUdp(const UdpPeer &peer, const char *text) {
  if (peer.port != 0 && udp.beginPacket(peer.address, peer.port) == 1) {
    udp.print(text);
    udp.endPacket();
  }
}

void sendToUdpCommand(const char *text) {
  sendUdp(commandPeer, text);
}

void sendToUdpPlan(const char *text) {
  sendUdp(planPeer, text);
}

void sendToBle(const char *text) {
  if (bleSerial.peerCount() == 1) {
    char line[128];
    const int size = snprintf(line, sizeof(line), "%s\n", text);
    if (size > 0 && size < int(sizeof(line))) {
      bleSerial.write(reinterpret_cast<const uint8_t *>(line), size);
    }
  }
}

BlePairing pairing(bleSerial, storage, sendToBle);

void sendPlanMessage(PlanRunner::Report send, int id, const char *text) {
  if (id == 0) {
    send(text);
    return;
  }
  char message[96];
  snprintf(message, sizeof(message), "PLAN %d %s", id, text);
  send(message);
}

void reportWifiPlan(const char *text) {
  if (wasConnected) {
    sendPlanMessage(sendToUdpPlan, activePlanId, text);
  }
}

void reportBlePlan(const char *text) {
  if (pairing.allowControl()) {
    sendPlanMessage(sendToBle, activePlanId, text);
  }
}

void sendToUsb(const char *text) {
  Serial.println(text);
}
bool deliverV2(const char *text);

void reportMicrophone(const char *text) {
  if (deliverV2(text)) return;
  if (!strcmp(text, "AUDIO PLAYING")) waitingReply = false;
  if (microphone.dialog && (!strncmp(text, "MIC ready ", 10) || !strncmp(text, "MIC full ", 9))) {
    waitingReply = microphone.hasSignal();
    waitSince = millis();
  }
  sendToUsb(text);
  if (pairing.allowMicrophone()) {
    sendToBle(text);
  }
}

void reportUsbPlan(const char *text) {
  sendPlanMessage(sendToUsb, activePlanId, text);
}

void reportLocalPlan(const char *text) {
  Serial.print("LOCAL ");
  Serial.println(text);
}

void runCommand(const char *message, unsigned long now, PlanRunner::Report send,
                PlanRunner::Report report, bool allowLegacyBlink) {
  if (strcmp(message, "PING") == 0) {
    send(allowLegacyBlink ? "ESP32 online" : "PONG");
    return;
  }
  cJSON *request = cJSON_ParseWithOpts(message, nullptr, true);
  const cJSON *id = cJSON_GetObjectItemCaseSensitive(request, "id");
  if (!cJSON_IsObject(request) ||
      (id && (!cJSON_IsNumber(id) || id->valueint <= 0 ||
              id->valuedouble != id->valueint))) {
    cJSON_Delete(request);
    send("ERR Invalid command");
    return;
  }
  const int requestId = id ? id->valueint : 0;
  if (send == sendToBle && !pairing.allowControl()) {
    sendPlanMessage(send, requestId, "ERR Pairing required");
  } else if (stableReading == LOW && holdHandled) {
    sendPlanMessage(send, requestId, "ERR Button held");
  } else if (runner.active()) {
    sendPlanMessage(send, requestId, "ERR Busy");
  } else {
    microphone.stopPlayback();
    if (send == sendToUdpCommand) {
      planPeer = commandPeer;
      eventPeer = commandPeer;
    }
    activePlanId = requestId;
    waitingReply=false;
    voice.cancel();
    runner.start(cJSON_GetObjectItemCaseSensitive(request, "steps"),
                 now, report, allowLegacyBlink && requestId == 0);
    if (runner.active()) {
      startOnRelease = false;
    }
  }
  cJSON_Delete(request);
}

void readWifiCommand(unsigned long now) {
  const int packetSize = udp.parsePacket();
  if (packetSize <= 0) {
    return;
  }
  commandPeer = {udp.remoteIP(), udp.remotePort()};
  const uint32_t mask = uint32_t(WiFi.subnetMask());
  if (commandPeer.port == 0 || commandPeer.address.type() != IPv4 || mask == 0 ||
      (uint32_t(commandPeer.address) & mask) != (uint32_t(WiFi.localIP()) & mask)) {
    udp.clear();
    return;
  }
  char message[commandCapacity];
  if (packetSize >= int(sizeof(message)) ||
      udp.read(reinterpret_cast<uint8_t *>(message), packetSize) != packetSize ||
      memchr(message, '\0', packetSize)) {
    udp.clear();
    sendToUdpCommand("ERR Invalid command");
    return;
  }
  message[packetSize] = '\0';
  if (!strcmp(message,"PING")) sendToUdpCommand("ESP32 online");
  else if (!strcmp(message,"DISCOVER 2")) {
    char info[64];
    snprintf(info,sizeof(info),"TOY 2 Toy-%06lX TCP 4211",
             static_cast<unsigned long>((ESP.getEfuseMac() >> 24) & 0xFFFFFF));
    sendToUdpCommand(info);
  } else if (message[0]=='{' && legacyAllowed()) {
    runCommand(message,now,sendToUdpCommand,reportWifiPlan,true);
  } else sendToUdpCommand("ERR authorization_required");
}

void reportWifiAddress(PlanRunner::Report reply) {
  if (WiFi.status() != WL_CONNECTED) {
    reply("WIFI OFFLINE");
    return;
  }
  char line[64];
  snprintf(line, sizeof(line), "WIFI ONLINE %s %u",
           WiFi.localIP().toString().c_str(), unsigned(discoveryPort));
  reply(line);
}

void readCommandLine(Stream &port, CommandLine &line, unsigned long now,
                     void (*handle)(const char *, unsigned long)) {
  if (now - line.lastByte >= 2000 && (line.length || line.overflow)) {
    memset(line.text,0,sizeof(line.text));
    line.length = 0;
    line.overflow = false;
  }
  for (size_t budget = 0; budget < 1024; ++budget) {
    const int byte = port.read();
    if (byte < 0) {
      break;
    }
    line.lastByte = now;
    if (byte == '\r' || byte == '\n') {
      if (line.overflow) {
        memset(line.text,0,sizeof(line.text));
        handle(nullptr, now);
      } else if (line.length != 0) {
        line.text[line.length] = '\0';
        handle(line.text, now);
        memset(line.text,0,sizeof(line.text));
      }
      line.length = 0;
      line.overflow = false;
    } else if (byte == 0 || line.length == sizeof(line.text) - 1) {
      line.overflow = true;
    } else if (!line.overflow) {
      line.text[line.length++] = static_cast<char>(byte);
    }
  }
}

void stopVoice() {
  waitingReply = false;
  voice.cancel();
  const bool playing = microphone.playing();
  microphone.stopPlayback();
  if (playing) reportMicrophone("AUDIO STOPPED");
}

bool audioCommand(const char *message, unsigned long now, bool ble, ToyMicrophone::Reply reply) {
  if (strncmp(message, "AUDIO ", 6)) return false;
  if (ble && !pairing.allowMicrophone()) {
    reply("AUDIO ERR authorization_required");
    return true;
  }
  const char *cmd = message + 6;
  if (!strcmp(cmd, "PUT")) {
    if (WiFi.status() != WL_CONNECTED) reply("AUDIO ERR offline");
    else if (runner.active() || microphone.busy() || stableReading == LOW) reply("AUDIO ERR busy");
    else voice.issue(now, WiFi.localIP(), ble, reply);
    return true;
  }
  if (!strcmp(cmd, "STOP")) {
    stopVoice();
  } else if (!strcmp(cmd, "EQ") || !strncmp(cmd, "EQ ", 3)) {
    if (cmd[2]) {
      if (cmd[3] < '0' || cmd[3] > '2' || cmd[4]) {
        reply("AUDIO ERR eq");
        return true;
      }
      if (microphone.playing()) {
        reply("AUDIO ERR busy");
        return true;
      }
      microphone.eq = cmd[3] - '0';
    }
    char result[16];
    snprintf(result, sizeof(result), "AUDIO EQ %u", unsigned(microphone.eq));
    reply(result);
    return true;
  } else if (!strncmp(cmd, "VOLUME ", 7)) {
    char *end = nullptr;
    const unsigned long level = strtoul(cmd+7, &end, 10);
    if (cmd[7] < '0' || cmd[7] > '9' || *end || level > 100) {
      reply("AUDIO ERR volume");
      return true;
    }
    microphone.volume = level;
  } else if (!strcmp(cmd,"DIALOG") || !strcmp(cmd,"LOCAL")) {
    if (microphone.busy()) {
      reply("AUDIO ERR busy");
      return true;
    }
    stopVoice();
    microphone.dialog = !strcmp(cmd, "DIALOG");
    bleDialog = ble && microphone.dialog;
    if (microphone.dialog) microphone.command("MIC ARM", [](const char *) {});
  } else if (strcmp(cmd,"STATUS")) {
    reply("AUDIO ERR command");
    return true;
  }
  char line[96];
  snprintf(line, sizeof(line), "AUDIO %s volume=%u mode=%s",
           microphone.active() ? "recording" : microphone.playing() ? "playing" :
           voice.pending() ? "upload" : waitingReply ? "waiting" : "idle",
           unsigned(microphone.volume), microphone.dialog ? "dialog" : "local");
  reply(line);
  return true;
}

#include "device_voice.h"
#include "dialog_v2.h"
#include "internet_ota.h"
#include "wifi_setup.h"
bool legacyAllowed() {
  if(millis()-legacySince>=600000) legacyUdp=false;
  return legacyUdp && millis()-legacySince<600000 && !control && !ownerLink.online()
    && !ownerLink.button() && !microphone.busy() && !microphone.dialog && !waitingReply && !voice.pending();
}
bool deliverV2(const char *text) {
  if(!control && DeviceVoice::mounted){
    if(!strncmp(text,"MIC ready ",10) || !strncmp(text,"MIC full ",9)){
      waitingReply=microphone.hasSignal() && DeviceVoice::submit();
      waitSince=millis();
      microphone.command("MIC CLEAR",[](const char*){});
      if(!waitingReply)Serial.println("DEVICE request failed");
    }
    return true;
  }
  if (!control) return false;
  eventV2(text);
  return true;
}

void handleBleCommand(const char *message, unsigned long now) {
  if (message) {
    if (!strncmp(message,"NET ",4)) {
      bool busy=wavDownload.inUse() || ownerLink.engaged() || (control && control!=sendToBle) ||
        microphone.busy() || waitingReply || runner.active() || voice.pending() ||
        pcmStream.data || udpAudio.active() || clips.uploading() || toyOta.busy() ||
        cloudPair.ticket(now) || stableReading==LOW;
      return ToyWifi::command(message+4,now,busy);
    }
    if (!strcmp(message, "CLOUD ID")) return sendToBle("CLOUD ID esp32-demo-01");
    if (!strncmp(message, "CLOUD NONCE ", 12)) {
      if (stableReading == LOW || digitalRead(buttonPin) == LOW || microphone.busy() ||
          runner.active() || waitingReply || ownerLink.button() || pairing.buttonRequest())
        return sendToBle("CLOUD ERR busy");
      const auto epoch = pairing.epoch();
      if (cloudEpoch != epoch) cloudPair.cancel();
      cloudEpoch = epoch;
      return cloudPair.request(message + 12, now, sendToBle);
    }
    if (cloudPair.ticket(now) && !strcmp(message,"PAIR")) return sendToBle("PAIR BUSY");
    if (ownerLink.button()) return sendToBle("PAIR BUSY");
    if (pairing.allowMicrophone() && dialogCommand(message,now,sendToBle)) return;
    if (control && control!=sendToBle && !strncmp(message,"{",1)) return sendToBle("ERR controlled");
    if (audioCommand(message, now, true, sendToBle)) return;
    if (strcmp(message, "WIFI STATUS") == 0) {
      reportWifiAddress(sendToBle);
      return;
    }
    if (strcmp(message, "MIC") == 0 || strncmp(message, "MIC ", 4) == 0) {
      if (pairing.allowMicrophone()) {
        if (!wavDownload.command(message, now, WiFi.status() == WL_CONNECTED,
                                 WiFi.localIP(), true, sendToBle)) {
          microphone.command(message, sendToBle, true);
        }
      } else {
        sendToBle("MIC ERR authorization_required");
      }
      return;
    }
    if (!pairing.command(message, now, runner.active())) {
      runCommand(message, now, sendToBle, reportBlePlan, true);
    }
  } else {
    sendToBle("ERR Invalid command");
  }
}

void readBleCommand(unsigned long now) {
  if (bleSerial.peerCount() != 1) {
    if(bleCommand.length) memset(bleCommand.text,0,sizeof(bleCommand.text));
    while (bleSerial.read() >= 0) {}
    bleCommand.length = 0;
    bleCommand.overflow = false;
    return;
  }
  readCommandLine(bleSerial, bleCommand, now, handleBleCommand);
}

void loadButtonPlan() {
  storageReady = storage.begin("toy-plans", false);
  if (!storageReady) {
    Serial.println("ERR Storage unavailable");
    return;
  }
  const size_t count = storage.getBytesLength(buttonPlanKey);
  if (count == 0 || count > PlanRunner::maxSteps) {
    return;
  }
  PlanRunner::Plan candidate;
  if (storage.getBytes(buttonPlanKey, candidate.steps, count) == count) {
    candidate.count = count;
    if (PlanRunner::valid(candidate)) {
      buttonPlan = candidate;
    }
  }
}

void saveButtonPlan(const char *json) {
  cJSON *request = cJSON_ParseWithOpts(json, nullptr, true);
  PlanRunner::Plan candidate;
  const char *error = PlanRunner::decode(
      cJSON_GetObjectItemCaseSensitive(request, "steps"), candidate);
  cJSON_Delete(request);
  if (error) {
    Serial.println(error);
    return;
  }
  const bool samePlan = candidate.count == buttonPlan.count &&
                        memcmp(candidate.steps, buttonPlan.steps, candidate.count) == 0;
  if (!samePlan &&
      (!storageReady || storage.putBytes(buttonPlanKey, candidate.steps, candidate.count) !=
                           candidate.count)) {
    Serial.println("ERR Could not save button plan");
    return;
  }
  buttonPlan = candidate;
  Serial.printf("SAVED steps=%u\n", unsigned(buttonPlan.count));
}

void runButtonPlan(unsigned long now) {
  if (stableReading == LOW && holdHandled) {
    reportLocalPlan("ERR Button held");
  } else {
    microphone.stopPlayback();
    runner.start(buttonPlan, now, reportLocalPlan);
  }
}

void handleUsbCommand(const char *message, unsigned long now) {
  if(message && !strcmp(message,"WAKE DEBUG")){
    auto &w=microphone.wake;
    Serial.printf("WDBG enabled=%d monitor=%d refs=%u,%u,%u gate=%.1f frames=%u trials=%u last=%u result=%s distance=%.3f limit=%.3f\n",
      w.enabled,microphone.monitoring,w.length(0),w.length(1),w.length(2),w.gate(),
      w.frames(),w.trials,w.lastFrames,w.reason,w.score,w.threshold);
    return;
  }
  if(message && !strcmp(message,"AUTO STATUS")) { InternetOTA::status(); return; }
  if(message && !strcmp(message,"FACE DEMO")) {
    ToyFace::preview=true;
    return;
  }
  if(message && !strcmp(message,"WIFI TEST DROP")) {
    if(control || microphone.busy() || voice.pending() || runner.active() ||
       waitingReply || ownerLink.online() || bleSerial.peerCount()) {
      Serial.println("WIFI BUSY");
    } else {
      Serial.println(WiFi.disconnect(false,false)?"WIFI DROP":"WIFI ERR");
    }
    return;
  }
  if(message && !strncmp(message,"OTA KEY ",8)) {
    toyOta.provision(message+8);
    memset(usbCommand.text,0,sizeof(usbCommand.text));
    return;
  }
  if(message && !strcmp(message,"OTA STATUS")) {
    auto running=esp_ota_get_running_partition();
    esp_ota_img_states_t state;
    bool valid=esp_ota_get_state_partition(running,&state)==ESP_OK && state==ESP_OTA_IMG_VALID;
    Serial.printf("OTA %s valid=%d key=%d\n",running->label,int(valid),
      int(storageReady && storage.isKey("otaKey")));
    return;
  }
  if(message && !strcmp(message,"MEM STATUS")) {
    Serial.printf("MEM %u %u\n",ESP.getFreeHeap(),ESP.getFreePsram());
    return;
  }
  if (message && !strncmp(message,"CLOUD KEY ",10)) {
    cloudPair.provision(message+10,sendToUsb);
    memset(usbCommand.text,0,sizeof(usbCommand.text));
    return;
  }
  if (message && !strcmp(message,"CRYPTO STATUS")) {
    Serial.println(cryptoReady ? "CRYPTO OK" : "CRYPTO FAILED");
    return;
  }
  if (message && (!strcmp(message,"LEGACY UDP ON") || !strcmp(message,"LEGACY UDP OFF"))) {
    legacySince=now;
    legacyUdp=!strcmp(message,"LEGACY UDP ON");
    Serial.println(message);
    return;
  }
  if (message && !strcmp(message,"PAIR RESET")) {
    dropControl();
    ownerLink.closeLink();
  } else if (message && dialogCommand(message,now,sendToUsb)) return;
  if (message && audioCommand(message, now, false, sendToUsb)) return;
  if (!message) {
    Serial.println("ERR Invalid command");
  } else if (strcmp(message, "WIFI STATUS") == 0) {
    reportWifiAddress(sendToUsb);
  } else if (strcmp(message, "MELODY") == 0) {
    microphone.playMelody(sendToUsb);
  } else if (strcmp(message, "MIC TONE") == 0) {
    microphone.makeTestTone(reportMicrophone);
  } else if (strncmp(message, "MIC FILE", 8) == 0 &&
             wavDownload.command(message, now, WiFi.status() == WL_CONNECTED,
                                 WiFi.localIP(), false, sendToUsb)) {
    return;
  } else if (microphone.command(message, sendToUsb)) {
    return;
  } else if (strncmp(message, "SAVE ", 5) == 0) {
    saveButtonPlan(message + 5);
  } else if (strcmp(message, "STATUS") == 0) {
    Serial.printf("BUTTON steps=%u\n", unsigned(buttonPlan.count));
  } else if (strcmp(message, "RUN") == 0) {
    runButtonPlan(now);
  } else if (strcmp(message, "STOP") == 0) {
    stopVoice();
    Serial.println(runner.stop() ? "STOPPED" : "IDLE");
  } else if (strcmp(message, "PAIR STATUS") == 0) {
    Serial.println(pairing.status());
  } else if (strcmp(message, "PAIR RESET") == 0) {
    DeviceVoice::aborted=true;
    DeviceVoice::suspend();
    DeviceVoice::enabled=false;
    if(storageReady && storage.isKey("deviceWake1"))storage.remove("deviceWake1");
    Serial.println(pairing.reset() ? "PAIR RESET OK" : "PAIR STORAGE ERROR");
  } else {
    runCommand(message, now, sendToUsb, reportUsbPlan, false);
  }
}

bool verifyRollbackLater() { return true; }
void setup() {
  Serial.begin(115200);
  Serial.printf("TRACE reset=%d output_pct=%d\n",int(esp_reset_reason()),ToyMicrophone::outputPercent);
  pinMode(buttonPin, INPUT_PULLUP);
  rgbLedWrite(rgbLedPin, 0, 0, 0);
  loadButtonPlan();
  pinMode(0, INPUT_PULLUP);
  if (storageReady) {
    uint8_t saved = storage.getUChar("speakerVol", 83);
    if (saved <= 100) microphone.volume = saved;
  }
  cloudPair.begin();
  setupSpeech();
  WiFi.useStaticBuffers(true);
  WiFi.onEvent([](WiFiEvent_t){wifiLost=true;},ARDUINO_EVENT_WIFI_STA_DISCONNECTED);
  WiFi.mode(WIFI_STA);
  WiFi.setSleep(false);
  WiFi.setAutoReconnect(false);
  // Remove the old driver profile. Pending passwords must stay in RAM.
  if(storageReady && !storage.isKey("wifi3")) WiFi.disconnect(false,true,300);
  WiFi.persistent(false);
  if(esp_wifi_set_storage(WIFI_STORAGE_RAM)!=ESP_OK) {
    Serial.println("NET ERR driver");
    storageReady=false;
  }
  if(storageReady) {
    InternetOTA::begin();
    if(storage.getBytesLength("staCfg")==sizeof(network))
      storage.getBytes("staCfg",&network,sizeof(network));
  }
  network.ssid[32]=network.password[64]=0;
#if __has_include("wifi_local.h")
  Serial.println("LOCAL_ONLY_BOOTSTRAP");
  if(storageReady && !storage.isKey("wifi3") && strcmp(wifiSsid,"YOUR_WIFI_SSID") && wifiSsid[0] &&
     strlen(wifiSsid)<=32 && strlen(wifiPassword)<=64) {
    ToyNetwork local{};
    strcpy(local.ssid,wifiSsid);
    strcpy(local.password,wifiPassword);
    if(memcmp(&network,&local,sizeof(network))) {
      network=local;
      if(!storageReady || storage.putBytes("staCfg",&network,sizeof(network))!=sizeof(network))
        Serial.println("AUTO network storage failed");
    }
  }
#endif
  ToyWifi::begin(network);
  ToyWifi::wipe(&network,sizeof(network));
  char deviceName[24];
  snprintf(deviceName, sizeof(deviceName), "Toy-%06lX",
           static_cast<unsigned long>((ESP.getEfuseMac() >> 24) & 0xFFFFFF));
  pairing.watchConnections();
  if (bleSerial.begin(deviceName) == BTStatus::OK) {
    pairing.begin(storageReady);
    Serial.printf("BLE: %s\n", deviceName);
    Serial.println(pairing.status());
  } else {
    pairing.begin(storageReady);
    Serial.println("ERR BLE init");
  }
  cryptoReady=ownerLink.selfTest(pairing);
  DeviceVoice::begin();
  ToyFace::begin();
  if(!cryptoReady) Serial.println("CRYPTO FAILED");
  esp_ota_img_states_t state;
  if(esp_ota_get_state_partition(esp_ota_get_running_partition(),&state)==ESP_OK &&
     state==ESP_OTA_IMG_PENDING_VERIFY) {
    if(storageReady && cryptoReady && psramFound()) esp_ota_mark_app_valid_cancel_rollback();
    else esp_ota_mark_app_invalid_rollback_and_reboot();
  }
}

void updateVolume(unsigned long now) {
  static bool raw=false, down=false, repeated=false, ready=false, volumeDirty=false;
  static unsigned long changed=0, stepAt=0, dirtyAt=0;
  static uint8_t observed=microphone.volume;
  const bool pressed=digitalRead(0)==LOW;
  if (pressed!=raw) { raw=pressed; changed=now; }
  int delta=0;
  if (now-changed>=30) {
    if (!ready) ready=!raw;
    if (ready && down!=raw) {
      down=raw;
      if (down) { stepAt=now; repeated=false; }
      else if (!repeated) delta=(changed-stepAt>=550)?-5:5;
    }
    if (down && now-stepAt >= (repeated?250UL:550UL)) {
      delta=-5;
      repeated=true;
      stepAt=now;
    }
  }
  if (delta) {
    microphone.volume=constrain(int(microphone.volume)+delta,0,100);
    char event[32];
    snprintf(event,sizeof(event),"VOL CHANGED %u",unsigned(microphone.volume));
    if (control) emit(event);
    if (control!=sendToUsb) sendToUsb(event);
  }
  if (observed!=microphone.volume) {
    observed=microphone.volume;
    dirtyAt=now;
    volumeDirty=true;
  }
  if (volumeDirty && storageReady && now-dirtyAt>=2000 && !microphone.busy() &&
      !runner.active() && !waitingReply && !voice.pending() && !udpAudio.active()) {
    volumeDirty=storage.putUChar("speakerVol",observed)!=1;
    dirtyAt=now;
    if (volumeDirty) Serial.println("VOL ERR storage");
  }
}

void updateButton(unsigned long now) {
  const int reading = digitalRead(buttonPin);
  if (reading != lastReading) {
    lastReading = reading;
    readingChangedAt = now;
  }
  const unsigned long holdUntil = reading == LOW ? now : readingChangedAt;
  if (stableReading == LOW && !holdHandled && holdUntil - pressedAt >= stopHoldMs) {
    holdHandled = true;
    if (cloudPress) { cloudPair.cancel(); return; }
    if(control) { cancelTurn("button_hold"); return; }
    stopVoice();
    Serial.println(runner.stop() ? "BUTTON STOPPED" : "BUTTON HELD");
  }
  if (reading == stableReading || now - readingChangedAt < debounceMs) {
    return;
  }

  stableReading = reading;
  if (stableReading == HIGH) {
    if (cloudPress) {
      const auto ticket = cloudPress;
      cloudPress = 0;
      if (!holdHandled && cloudEpoch == pairing.epoch() && bleSerial.peerCount() == 1)
        cloudPair.confirm(ticket,now,sendToBle);
      return;
    }
    if (!holdHandled) {
      if (wifiTicket) {
        ownerLink.confirm(wifiTicket,pairing);
      } else if (stopMicOnRelease || microphone.active()) {
        microphone.stop(reportMicrophone);
      } else if (pairRequestOnPress != 0) {
        pairing.confirm(pairRequestOnPress, now);
      } else if (startOnRelease && microphone.armed()) {
        voice.cancel();
        wavDownload.revoke();
        if(DeviceVoice::mounted)microphone.command("MIC START",reportMicrophone);
        else microphone.toggle(reportMicrophone);
      } else if (startOnRelease && buttonPlan.count != 0) {
        runButtonPlan(now);
      }
    }
    return;
  }

  pressedAt = readingChangedAt;
  holdHandled = false;
  wifiTicket=ownerLink.ticket();
  if(wifiTicket) return;
  cloudPress = cloudEpoch == pairing.epoch() ? cloudPair.ticket(now) : 0;
  if (cloudPress) return;
  pairRequestOnPress = pairing.buttonRequest();
  startOnRelease = !runner.active() && !microphone.playing();
  stopMicOnRelease = microphone.active();
  if (microphone.playing() || waitingReply || voice.pending() || (control && runner.active())) {
    startOnRelease = false;
    pairRequestOnPress = 0;
    if(control) cancelTurn("button");
    else stopVoice();
  }
  ++presses;
  char message[32];
  snprintf(message, sizeof(message), "Presses: %lu", presses);
  if (control) emit(message);
  else if (pairing.allowMicrophone()) {
    sendToBle(message);
  }
}

void updateAudioLight() {
  static int previous = -1;
  if(ownerLink.button()) {
    ToyFace::mode=ToyFace::Pair;
    static constexpr uint8_t palette[][3]={{0,0,0},{25,0,0},{0,25,0},{0,0,25},{20,20,20}};
    const int c=ownerLink.color();
    if(previous!=10+c) rgbLedWrite(rgbLedPin,palette[c][0],palette[c][1],palette[c][2]);
    previous=10+c;
    return;
  }
  const int current = (pairing.buttonRequest() || cloudPair.ticket(millis())) ? 4 :
    microphone.active() ? 1 : pcmStream.paused ? 5 : microphone.playing() ? 2 :
    (pcmStream.data || clips.uploading() || voice.pending()) ? 5 : waitingReply ? 3 : 0;
  ToyFace::mode=current;
  const int strength=min(220,microphone.facePeak/(current==1?4:60));
  if(strength>ToyFace::meter.load()) ToyFace::meter=strength;
  microphone.facePeak=0;
  if (runner.blinking()) {
    previous = -1;
  } else if(current==0 && (ToyWifi::joining || ToyWifi::scanning || WiFi.status()!=WL_CONNECTED || InternetOTA::reach==3)){
    int indicator=ToyWifi::joining || ToyWifi::scanning?30:WiFi.status()!=WL_CONNECTED?31:32;
    if(previous!=indicator) rgbLedWrite(rgbLedPin,indicator==30?0:12,indicator==30?7:4,indicator==31?0:14);
    previous=indicator;
  } else if (current != previous) {
    static constexpr uint8_t colors[][3] = {{0,5,0},{15,0,0},{15,15,15},{16,10,0},{14,0,14},{0,0,20}};
    rgbLedWrite(rgbLedPin, colors[current][0], colors[current][1], colors[current][2]);
    previous = current;
  }
}

void loop() {
  const unsigned long now = millis();
  if (cloudEpoch != pairing.epoch()) cloudPair.cancel();
  if (pairing.poll(now)) {
    memset(bleCommand.text,0,sizeof(bleCommand.text));
    bleCommand.length = 0;
    bleCommand.overflow = false;
  }
  // Avoid a synchronous network-stack query on every millisecond of audio.
  static IPAddress ip;
  static uint32_t checkedAt=0;
  const bool lost=wifiLost.exchange(false);
  if(lost || !uint32_t(ip) || now-checkedAt>=250) {
    checkedAt=now;
    ip=WiFi.status()==WL_CONNECTED ? WiFi.localIP() : IPAddress();
  }
  const bool up=WiFi.status()==WL_CONNECTED && uint32_t(ip)!=0;
  const bool connected=up && !lost && (!wasConnected || ip==boundIp);
  const bool needsAuth=ToyWifi::joining || ToyWifi::scanning || ToyWifi::found>=0;
  ToyWifi::poll(now,up,needsAuth && pairing.allowMicrophone(),pairing.epoch());
  if(cryptoReady) ownerLink.poll(connected && !ToyWifi::joining,pairing,ownerCommand);
  toyOta.poll(ownerLink.online());
  InternetOTA::poll(connected, !ToyWifi::joining && !ToyWifi::scanning && storageReady && cryptoReady && !toyOta.busy() &&
    !ownerLink.engaged() && !control && !bleSerial.peerCount() && !microphone.busy() &&
    !microphone.hasRecording() && !microphone.dialog && !waitingReply && !runner.active() &&
    !voice.pending() && !pcmStream.data && !clips.uploading() && !udpAudio.active() &&
    !cloudPair.ticket(now) && !pairing.buttonRequest() && stableReading==HIGH &&
    digitalRead(buttonPin)==HIGH && digitalRead(0)==HIGH);
  if(toyOta.busy()) { ToyFace::mode=ToyFace::Update; delay(1); return; }
  if ((control==sendOwner && !ownerLink.online()) ||
      (control==sendToBle && !pairing.allowMicrophone())) dropControl();
  if(bleDialog && !pairing.allowMicrophone()) {
    bleDialog=microphone.dialog=false;
    cancelTurn();
    microphone.abortRecord();
  }
  timedV2();
  if(udpAudio.active()) {
    if(!connected) cancelTurn("wifi_lost");
    else udpAudio.poll(pcmStream,acceptAudio,turn);
  }
  if(DeviceVoice::enabled && control && control!=sendToUsb && !microphone.busy() &&
     !runner.active() && !voice.pending() && !turn[0] && !waitingReply &&
     uint32_t(millis()-configActivity)>=30000){
    emit("DEVICE RESUME");dropControl();
  }
  DeviceVoice::poll(connected);
  if(!control && connected && !microphone.busy() && !DeviceVoice::pending)
    DeviceVoice::restore();
  if(!connected && DeviceVoice::mounted && !microphone.playing()){
    if(microphone.active())microphone.abortRecord();
    DeviceVoice::suspend();
  }
  updateButton(now);
  updateVolume(now);
  if (connected && !wasConnected && udp.begin(discoveryPort)) {
    Serial.printf("TRACE wifi rssi=%d power_qdb=%d\n",int(WiFi.RSSI()),int(WiFi.getTxPower()));
    boundIp=ip;
    Serial.print("ESP32 IP: ");
    Serial.println(WiFi.localIP());
    sendUdp({WiFi.broadcastIP(), discoveryPort}, "ESP32 online");
    lastHeartbeatAt = now;
    wasConnected = true;
  } else if (!connected && wasConnected) {
    udp.stop();
    commandPeer = {};
    planPeer = {};
    eventPeer = {};
    wasConnected = false;
  } else if (wasConnected && now - lastHeartbeatAt >= heartbeatMs) {
    sendUdp({WiFi.broadcastIP(), discoveryPort}, "ESP32 online");
    sendUdp(eventPeer, "ESP32 online");
    lastHeartbeatAt = now;
  }

  runner.update(millis());  // ownerLink.poll() may have started a step this tick.
  static uint32_t discoveryAt=0;
  if (wasConnected && now-discoveryAt>=15) {
    discoveryAt=now;
    readWifiCommand(now);
  }
  readBleCommand(millis());
  if(Serial.available()) readCommandLine(Serial, usbCommand, now, handleUsbCommand);
  microphone.monitor((((control==sendOwner || control==sendToBle) && microphone.dialog) || DeviceVoice::mounted) && !DeviceVoice::pending && !turn[0] &&
    !waitingReply && !runner.active() && !voice.pending() && !pcmStream.data &&
    !clips.uploading() && !pairing.buttonRequest() && !cloudPair.ticket(millis()) &&
    stableReading==HIGH,reportMicrophone);
  microphone.update(reportMicrophone);
  if (!control && waitingReply && millis() - waitSince >= 60000) {
    waitingReply = false;
    reportMicrophone("AUDIO TIMEOUT");
  }
  voice.update(now, connected, pairing.allowMicrophone(), runner.active() || stableReading == LOW,
               microphone, reportMicrophone);
  updateAudioLight();
  wavDownload.update(now, connected, pairing.allowMicrophone());
  delay(1);
}
