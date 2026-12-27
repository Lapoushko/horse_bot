#pragma once

#include <Arduino.h>
#include <BLE.h>
#include <Preferences.h>
#include <atomic>
#include <psa/crypto.h>

class BlePairing {
 public:
  using Reply = void (*)(const char *);

  BlePairing(BLEStream &stream, Preferences &storage, Reply reply)
      : stream(stream), storage(storage), reply(reply) {}

  void watchConnections() {
    stream.onConnect([this](const BLEConnInfo &) { ++linkEpoch; });
    stream.onDisconnect([this](const BLEConnInfo &, uint8_t) { ++linkEpoch; });
  }

  void begin(bool storageReady) {
    ready = storageReady && psa_crypto_init() == PSA_SUCCESS;
    if (storageReady && storage.isKey(ownerKey)) {
      linked = true;
      keyValid = storage.getBytesLength(ownerKey) == sizeof(owner) &&
                 storage.getBytes(ownerKey, owner, sizeof(owner)) == sizeof(owner);
    }
    auto security = BLE.getSecurity();
    security.setIOCapability(BLEIOCapability::NoInputNoOutput);
    security.setAuthenticationMode(true, false, true);
  }

  // The merged BLE stream must drop partial input whenever peers change.
  bool poll(unsigned long now) {
    const uint32_t epoch = linkEpoch.load();
    if (epoch != currentEpoch) {
      currentEpoch = epoch;
      clearSession();
      discardInput();
      return true;
    }
    if (stage == Stage::Idle) {
      return false;
    }
    if (now - stageStarted >= timeoutMs) {
      stage = Stage::Idle;
      reply("PAIR TIMEOUT");
    } else if (stage == Stage::EncryptPair || stage == Stage::EncryptAuth) {
      if (encrypted()) {
        const bool enrolling = stage == Stage::EncryptPair;
        discardInput();
        enter(enrolling ? Stage::PairKey : Stage::AuthKey, now);
        reply(enrolling ? "PAIR READY" : "AUTH READY");
        return true;
      }
    }
    return false;
  }

  uint32_t buttonRequest() const {
    return stage == Stage::Button && linkCurrent() ? requestId : 0;
  }

  void confirm(uint32_t pressedRequest, unsigned long now) {
    if (pressedRequest != 0 && buttonRequest() == pressedRequest &&
        now - stageStarted < timeoutMs) {
      encrypt(Stage::EncryptPair, now);
    }
  }

  bool allowControl() const {
    return ready && linkCurrent() && stage == Stage::Idle &&
           (!linked || (authorized && encrypted()));
  }

  bool allowMicrophone() const {
    return linked && allowControl();
  }
  uint32_t epoch() const { return linkEpoch.load(); }

  uint16_t mtu() const {
    auto peer = currentPeer();
    return peer ? peer.getMTU() : 23;
  }
  bool unlinked() const { return ready && !linked && stage == Stage::Idle; }
  bool copyDigest(uint8_t *dst) const {
    if (!ready || !linked || !keyValid) return false;
    memcpy(dst, owner, 32);
    return true;
  }
  bool enrollDigest(const uint8_t *digest) {
    if (!unlinked() || storage.putBytes(ownerKey, digest, 32) != 32) return false;
    memcpy(owner, digest, 32);
    linked = keyValid = true;
    authorized = false;
    return true;
  }

  const char *status() const {
    return !ready ? "PAIR UNAVAILABLE" :
           linked ? "PAIR LINKED" : "PAIR UNLINKED";
  }

  bool reset() {
    if (!ready || (linked && !storage.remove(ownerKey))) {
      return false;
    }
    linked = false;
    keyValid = false;
    memset(owner, 0, sizeof(owner));
    clearSession();
    return true;
  }

  bool command(const char *line, unsigned long now, bool busy) {
    if (strcmp(line, "PAIR STATUS") == 0) {
      reply(status());
    } else if (strcmp(line, "PAIR") == 0) {
      if (!ready || !linkCurrent()) {
        reply("PAIR UNAVAILABLE");
      } else if (linked) {
        reply("PAIR LINKED");
      } else if (busy || stage != Stage::Idle) {
        reply("PAIR BUSY");
      } else {
        if (++requestId == 0) {
          ++requestId;
        }
        enter(Stage::Button, now);
        reply("PAIR WAIT BUTTON");
      }
    } else if (strcmp(line, "AUTH") == 0) {
      if (!ready || !linked || !keyValid) {
        reply("AUTH UNAVAILABLE");
      } else if (stage != Stage::Idle) {
        reply("PAIR BUSY");
      } else {
        authorized = false;
        encrypt(Stage::EncryptAuth, now);
      }
    } else if (strncmp(line, "PAIR KEY ", 9) == 0) {
      acceptKey(line + 9, Stage::PairKey);
    } else if (strncmp(line, "AUTH KEY ", 9) == 0) {
      acceptKey(line + 9, Stage::AuthKey);
    } else {
      return false;
    }
    return true;
  }

 private:
  enum class Stage { Idle, Button, EncryptPair, PairKey, EncryptAuth, AuthKey };
  static constexpr char ownerKey[] = "ble-owner-v1";
  static constexpr unsigned long timeoutMs = 30000;
  static constexpr size_t digestSize = 32;

  bool linkCurrent() const {
    return currentEpoch == linkEpoch.load() && stream.peerCount() == 1;
  }

  BLEConnInfo currentPeer() const {
    if (linkCurrent()) {
      const auto peers = stream.peers();
      if (peers.size() == 1 && linkCurrent()) {
        return peers.front();
      }
    }
    return {};
  }

  bool encrypted() const {
    const auto peer = currentPeer();
    return peer && peer.isEncrypted();
  }

  void discardInput() {
    // BLEStream's RX buffer has a fixed capacity.
    const int buffered = stream.available();
    for (int i = 0; i < buffered; ++i) {
      stream.read();
    }
  }

  void enter(Stage next, unsigned long now) {
    stage = next;
    stageStarted = now;
  }

  void clearSession() {
    stage = Stage::Idle;
    authorized = false;
  }

  void encrypt(Stage next, unsigned long now) {
    const auto peer = currentPeer();
    if (!peer || (!peer.isEncrypted() &&
                  BLE.getSecurity().startSecurity(peer) != BTStatus::OK)) {
      stage = Stage::Idle;
      reply("PAIR SECURITY ERROR");
      return;
    }
    enter(next, now);
  }

  static int hexDigit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
  }

  static bool hashKey(const char *hex, uint8_t (&digest)[digestSize]) {
    uint8_t key[digestSize];
    if (strlen(hex) != sizeof(key) * 2) {
      return false;
    }
    for (size_t i = 0; i < sizeof(key); ++i) {
      const int high = hexDigit(hex[i * 2]);
      const int low = hexDigit(hex[i * 2 + 1]);
      if (high < 0 || low < 0) {
        return false;
      }
      key[i] = (high << 4) | low;
    }
    size_t written = 0;
    return psa_hash_compute(PSA_ALG_SHA_256, key, sizeof(key), digest, sizeof(digest),
                            &written) == PSA_SUCCESS && written == sizeof(digest);
  }

  void acceptKey(const char *hex, Stage expected) {
    const bool enrolling = expected == Stage::PairKey;
    uint8_t digest[digestSize];
    if (stage != expected || !encrypted() || !hashKey(hex, digest)) {
      reply(enrolling ? "PAIR KEY REJECTED" : "AUTH DENIED");
      return;
    }
    if (enrolling) {
      if (storage.putBytes(ownerKey, digest, sizeof(digest)) != sizeof(digest)) {
        stage = Stage::Idle;
        reply("PAIR STORAGE ERROR");
        return;
      }
      memcpy(owner, digest, sizeof(owner));
      linked = true;
      keyValid = true;
      authorized = true;
    } else {
      uint8_t difference = 0;
      for (size_t i = 0; i < sizeof(owner); ++i) {
        difference |= owner[i] ^ digest[i];
      }
      authorized = difference == 0;
    }
    stage = Stage::Idle;
    reply(enrolling ? "PAIR OK" : authorized ? "AUTH OK" : "AUTH DENIED");
  }

  BLEStream &stream;
  Preferences &storage;
  Reply reply;
  std::atomic<uint32_t> linkEpoch{1};
  uint32_t currentEpoch = 0;
  uint32_t requestId = 0;
  Stage stage = Stage::Idle;
  unsigned long stageStarted = 0;
  uint8_t owner[digestSize] = {};
  bool ready = false;
  bool linked = false;
  bool keyValid = false;
  bool authorized = false;
};
