#pragma once

#include <Network.h>
#include <esp_random.h>
#include <lwip/sockets.h>
#include "microphone.h"

class WavDownload {
 public:
  explicit WavDownload(const ToyMicrophone &source) : microphone(source) {}

  bool command(const char *line, unsigned long now, bool connected, IPAddress ip,
               bool viaBle, ToyMicrophone::Reply reply) {
    if (strcmp(line, "MIC FILE") == 0) {
      reply("MIC ERR recording_id");
      return true;
    }
    if (strncmp(line, "MIC FILE ", 9) != 0) {
      return false;
    }
    char *end = nullptr;
    const unsigned long id = strtoul(line + 9, &end, 10);
    if (line[9] < '0' || line[9] > '9' || *end != '\0') {
      reply("MIC ERR recording_id");
      return true;
    }
    size_t pcmBytes = 0;
    if (!connected) {
      reply("MIC ERR wifi_unavailable");
    } else if (!microphone.completedPcm(id, pcmBytes)) {
      reply("MIC ERR no_completed_audio");
    } else if (!microphone.hasSignal()) {
      reply("MIC ERR no_signal");
    } else if (sendingFile) {
      reply("MIC ERR download_busy");
    } else {
      closeClient();
      server.begin();
      if (!server) {
        reply("MIC ERR http_unavailable");
        return true;
      }
      uint8_t randomBytes[16];
      esp_fill_random(randomBytes, sizeof(randomBytes));
      memcpy(path, "/mic/", 5);
      constexpr char hex[] = "0123456789abcdef";
      for (size_t i = 0; i < sizeof(randomBytes); ++i) {
        path[5 + 2 * i] = hex[randomBytes[i] >> 4];
        path[6 + 2 * i] = hex[randomBytes[i] & 15];
      }
      path[37] = '\0';
      issuedAt = now;
      recordingId = id;
      bleGrant = viaBle;
      char response[112];
      snprintf(response, sizeof(response), "MIC FILE %lu %u http://%s:%u%s",
               id, unsigned(pcmBytes + sizeof(wav)), ip.toString().c_str(), unsigned(port), path);
      reply(response);
    }
    return true;
  }

  void update(unsigned long now, bool connected, bool bleAuthorized) {
    if (!server) {
      return;
    }
    size_t pcmBytes = 0;
    const uint8_t *pcm = microphone.completedPcm(recordingId, pcmBytes);
    if (!connected || (bleGrant && !bleAuthorized) || !pcm ||
        (!sendingFile && (path[0] == '\0' || now - issuedAt >= 60000))) {
      revoke();
      return;
    }
    if (client.fd() < 0) {
      client = server.accept();
      progressAt = now;
      return;
    }
    if (now - progressAt >= (responseLength ? 5000UL : 3000UL)) {
      closeClient();
      return;
    }
    if (!responseLength) {
      readRequest(pcmBytes, now);
    } else if (responseSent < responseLength) {
      sendSome(reinterpret_cast<const uint8_t *>(response), responseLength, responseSent, now);
    } else if (!sendingFile) {
      closeClient();
    } else if (wavSent < sizeof(wav)) {
      sendSome(wav, sizeof(wav), wavSent, now);
    } else if (pcmSent < pcmBytes) {
      sendSome(pcm, pcmBytes, pcmSent, now);
    } else {
      closeClient();
    }
  }

  bool inUse() { return client.fd()>=0 || path[0]!=0; }

  void revoke() {
    closeClient();
    if (server) {
      server.end();
    }
    path[0] = '\0';
  }

 private:
  static constexpr uint16_t port = 8080;

  void closeClient() {
    client.stop();
    requestLength = headerBytes = lineBytes = 0;
    responseLength = responseSent = wavSent = pcmSent = 0;
    requestLineDone = sendingFile = false;
  }

  void readRequest(size_t pcmBytes, unsigned long now) {
    char input[256];
    const int received = recv(client.fd(), input, sizeof(input), MSG_DONTWAIT);
    if (received <= 0) {
      if (received == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) {
        closeClient();
      }
      return;
    }
    for (int i = 0; i < received; ++i) {
      if (++headerBytes > 4096 || input[i] == '\0') {
        closeClient();
        return;
      }
      if (input[i] == '\n') {
        if (requestLineDone && lineBytes == 0) {
          prepareResponse(pcmBytes);
          progressAt = now;
          return;
        }
        requestLineDone = true;
        lineBytes = 0;
      } else if (input[i] != '\r') {
        ++lineBytes;
        if (!requestLineDone) {
          if (requestLength == sizeof(request) - 1) {
            closeClient();
            return;
          }
          request[requestLength++] = input[i];
        }
      }
    }
  }

  void prepareResponse(size_t pcmBytes) {
    request[requestLength] = '\0';
    char expected[64];
    snprintf(expected, sizeof(expected), "GET %s HTTP/1.1", path);
    sendingFile = strcmp(request, expected) == 0;
    if (!sendingFile) {
      expected[strlen(expected) - 1] = '0';
      sendingFile = strcmp(request, expected) == 0;
    }
    if (sendingFile) {
      path[0] = '\0';
      ToyMicrophone::wavHeader(wav, pcmBytes);
      responseLength = snprintf(response, sizeof(response),
          "HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\n"
          "Content-Disposition: attachment; filename=\"cu21-%lu.wav\"\r\n"
          "Content-Length: %u\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
          recordingId, unsigned(pcmBytes + sizeof(wav)));
    } else {
      responseLength = snprintf(response, sizeof(response),
          "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }
  }

  void sendSome(const uint8_t *buffer, size_t length, size_t &position, unsigned long now) {
    const size_t count = min(length - position, size_t(4096));
    const int written = send(client.fd(), buffer + position, count, MSG_DONTWAIT);
    if (written > 0) {
      position += size_t(written);
      progressAt = now;
    } else if (written == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) {
      closeClient();
    }
  }

  const ToyMicrophone &microphone;
  NetworkServer server{port, 1};
  NetworkClient client;
  char path[38] = {};
  char request[96];
  char response[208];
  uint8_t wav[44];
  unsigned long issuedAt = 0;
  unsigned long progressAt = 0;
  unsigned long recordingId = 0;
  size_t requestLength = 0;
  size_t headerBytes = 0;
  size_t lineBytes = 0;
  size_t responseLength = 0;
  size_t responseSent = 0;
  size_t wavSent = 0;
  size_t pcmSent = 0;
  bool bleGrant = false;
  bool requestLineDone = false;
  bool sendingFile = false;
};
