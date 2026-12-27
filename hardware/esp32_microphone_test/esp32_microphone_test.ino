#include <ESP_I2S.h>

constexpr int bitClockPin = 5;
constexpr int wordSelectPin = 6;
constexpr int microphoneDataPin = 8;
constexpr uint32_t sampleRate = 16000;

struct AudioFrame {
  int32_t left;
  int32_t right;
};

I2SClass microphone;
AudioFrame frames[256];
bool microphoneReady = false;
uint64_t leftSum = 0;
uint64_t rightSum = 0;
size_t windowFrames = 0;

uint32_t level(int32_t sample) {
  const int64_t value = sample;
  return static_cast<uint32_t>(value < 0 ? -value : value) >> 16;
}

void setup() {
  Serial.begin(115200);
  microphone.setPins(bitClockPin, wordSelectPin, -1, microphoneDataPin);
  microphoneReady = microphone.begin(I2S_MODE_STD, sampleRate,
                                     I2S_DATA_BIT_WIDTH_32BIT, I2S_SLOT_MODE_STEREO);
  microphone.setTimeout(150);
  Serial.println(microphoneReady ? "I2S RX READY" : "ERR I2S init");
}

void loop() {
  if (!microphoneReady) {
    delay(100);
    return;
  }
  const size_t count = microphone.readBytes(reinterpret_cast<char *>(frames),
                                            sizeof(frames)) / sizeof(AudioFrame);
  if (count == 0) {
    Serial.println("ERR No I2S samples");
    delay(250);
    return;
  }
  for (size_t i = 0; i < count; ++i) {
    leftSum += level(frames[i].left);
    rightSum += level(frames[i].right);
  }
  windowFrames += count;
  if (windowFrames >= sampleRate / 5) {
    Serial.printf("L:%u R:%u\n", unsigned(leftSum / windowFrames),
                  unsigned(rightSum / windowFrames));
    leftSum = 0;
    rightSum = 0;
    windowFrames = 0;
  }
}
