#pragma once
#include "microphone.h"
#include <Network.h>
#include <esp_random.h>
#include <lwip/sockets.h>

class VoiceUpload {
 public:
  bool pending() { return bool(server) && !answer; }
  void cancel() {
    resetClient();
    if (server) server.end();
    path[0] = 0;
  }
  void issue(unsigned long now, IPAddress ip, bool ble, ToyMicrophone::Reply reply) {
    cancel();
    server.begin();
    if (!server) return reply("AUDIO ERR http");
    snprintf(path, sizeof(path), "/voice/%08x%08x%08x%08x",
             esp_random(), esp_random(), esp_random(), esp_random());
    started = now;
    viaBle = ble;
    char line[112];
    snprintf(line, sizeof(line), "AUDIO URL http://%s:8081%s", ip.toString().c_str(), path);
    reply(line);
  }

  void update(unsigned long now, bool connected, bool authorized, bool blocked,
              ToyMicrophone &mic, ToyMicrophone::Reply report) {
    if (!server) return;
    if (!connected || (viaBle && !authorized) ||
        (!answer && (blocked || mic.busy() || now - started >= 60000))) {
      cancel();
      return;
    }
    if (client.fd() < 0) {
      client = server.accept();
      progress = now;
      return;
    }
    if (now - progress >= 5000) return drop();
    if (answer) {
      const int n = send(client.fd(), answer + sent, strlen(answer) - sent, MSG_DONTWAIT);
      if (n > 0) {
        sent += n;
        if (sent == strlen(answer)) drop();
      } else if (!n || (errno != EAGAIN && errno != EWOULDBLOCK)) drop();
      return;
    }
    uint8_t buf[1460];
    const int n = recv(client.fd(), buf, sizeof(buf), MSG_DONTWAIT);
    if (n <= 0) {
      if (!n || (errno != EAGAIN && errno != EWOULDBLOCK)) drop();
      return;
    }
    progress = now;
    int i = 0;
    while (!body && i < n) {
      const char c = buf[i++];
      if (!c || used >= sizeof(header)-1) return fail();
      header[used++] = c;
      if (used < 4 || memcmp(header + used - 4, "\r\n\r\n", 4)) continue;
      header[used] = 0;
      if (!parse()) return fail();
      body = static_cast<uint8_t *>(heap_caps_malloc(length, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
      if (!body) {
        answer = "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        return;
      }
    }
    if (!body) return;
    if (size_t(n-i) > length - received) return fail();
    memcpy(body + received, buf+i, n-i);
    received += n-i;
    if (received != length) return;
    uint8_t wav[44];
    ToyMicrophone::wavHeader(wav, length-44);
    if (memcmp(body, wav, 44)) return fail();
    memmove(body, body+44, length-44);
    if (!mic.speak(reinterpret_cast<int16_t *>(body), (length-44)/2)) {
      report("AUDIO ERR speaker_init");
      answer = "HTTP/1.1 503 Busy\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
      return;
    }
    body = nullptr;
    path[0] = 0;
    answer = "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    report("AUDIO PLAYING");
  }

 private:
  void fail() { answer = "HTTP/1.1 400 Invalid\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"; }
  void drop() {
    if (!path[0]) cancel();
    else resetClient();
  }
  void resetClient() {
    client.stop();
    free(body);
    body = nullptr;
    answer = nullptr;
    used = received = length = sent = 0;
  }
  bool parse() {
    char expected[64];
    snprintf(expected, sizeof(expected), "PUT %s HTTP/1.1", path);
    char *ctx = nullptr;
    char *line = strtok_r(header, "\r\n", &ctx);
    if (!line || strcmp(line, expected)) return false;
    while ((line = strtok_r(nullptr, "\r\n", &ctx))) {
      if (!strncasecmp(line, "Transfer-Encoding:", 18)) return false;
      if (strncasecmp(line, "Content-Length:", 15)) continue;
      if (length) return false;
      char *p = line + 15;
      while (*p == ' ') ++p;
      if (*p < '0' || *p > '9') return false;
      length = strtoul(p, &p, 10);
      if (*p || length <= 44 || length > 960044 || length % 2) return false;
    }
    return length != 0;
  }
  NetworkServer server{8081,1};
  NetworkClient client;
  char header[2048], path[40] = {};
  uint8_t *body = nullptr;
  const char *answer = nullptr;
  size_t used=0, received=0, length=0, sent=0;
  unsigned long started=0, progress=0;
  bool viaBle=false;
};
