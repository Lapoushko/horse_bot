#pragma once
#include <Preferences.h>
#include <psa/crypto.h>

class CloudPair {
 public:
  using Reply = void (*)(const char *);
  static constexpr char deviceId[] = "esp32-demo-01";

  void begin() {
    if (storage.begin("cloud-pair", false) && storage.getBytesLength("key") == sizeof(key)) {
      configured = storage.getBytes("key", key, sizeof(key)) == sizeof(key);
    }
  }
  void provision(const char *hex, Reply reply) {
    uint8_t bytes[32] = {};
    bool valid = isHex(hex);
    if (valid) {
      for (size_t i = 0; i < sizeof(bytes); ++i) {
        bytes[i] = (digit(hex[2*i]) << 4) | digit(hex[2*i+1]);
      }
      valid = storage.putBytes("key", bytes, sizeof(bytes)) == sizeof(bytes);
    }
    if (valid) {
      memcpy(key, bytes, sizeof(key));
      configured = true;
      cancel();
    }
    volatile uint8_t *wipe = bytes;
    for (size_t i = 0; i < sizeof(bytes); ++i) wipe[i] = 0;
    reply(valid ? "CLOUD KEY OK" : "CLOUD KEY ERROR");
  }
  void cancel() { pending = 0; nonce[0] = 0; }
  uint32_t ticket(unsigned long now) {
    if (pending && now - started >= 120000UL) cancel();
    return pending;
  }
  void request(const char *value, unsigned long now, Reply reply) {
    if (!configured) return reply("CLOUD ERR unconfigured");
    if (!isHex(value)) return reply("CLOUD ERR nonce");
    if (ticket(now)) return reply("CLOUD ERR busy");
    memcpy(nonce, value, sizeof(nonce));
    started = now;
    if (++sequence == 0) ++sequence;
    pending = sequence;
    reply("CLOUD WAIT BUTTON");
  }
  void confirm(uint32_t pressed, unsigned long now, Reply reply) {
    if (!pressed || pressed != ticket(now)) return;
    char message[112];
    int size = snprintf(message, sizeof(message), "esp32-toy-pair-v1:%s:%s", deviceId, nonce);
    cancel();
    char line[77]="CLOUD PROOF ";
    if(!dialogMac(message,size,line+12))return reply("CLOUD ERR crypto");
    reply(line);
  }
  bool dialogMac(const char *message,size_t size,char *out){
    if(!configured)return false;
    const auto alg = PSA_ALG_HMAC(PSA_ALG_SHA_256);
    psa_key_attributes_t attrs = PSA_KEY_ATTRIBUTES_INIT;
    psa_set_key_type(&attrs, PSA_KEY_TYPE_HMAC);
    psa_set_key_algorithm(&attrs, alg);
    psa_set_key_usage_flags(&attrs, PSA_KEY_USAGE_SIGN_MESSAGE);
    psa_key_id_t id = 0;
    if (psa_import_key(&attrs, key, sizeof(key), &id) != PSA_SUCCESS)
      return false;
    uint8_t mac[32];
    size_t written = 0;
    auto result = psa_mac_compute(id, alg, reinterpret_cast<const uint8_t *>(message),
                                  size, mac, sizeof(mac), &written);
    psa_destroy_key(id);
    if (result != PSA_SUCCESS || written != sizeof(mac)) return false;
    const char *hex = "0123456789abcdef";
    for (size_t i = 0; i < sizeof(mac); ++i) {
      out[2*i] = hex[mac[i] >> 4];
      out[1+2*i] = hex[mac[i] & 15];
    }
    out[64]=0;return true;
  }

 private:
  static int digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    return -1;
  }
  static bool isHex(const char *s) {
    if (strlen(s) != 64) return false;
    for (size_t i = 0; i < 64; ++i) if (digit(s[i]) < 0) return false;
    return true;
  }
  Preferences storage;
  uint8_t key[32] = {};
  char nonce[65] = {};
  bool configured = false;
  unsigned long started = 0;
  uint32_t pending = 0, sequence = 0;
};
