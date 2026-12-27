#include <ESP_I2S.h>
#include <math.h>

constexpr int buttonPin = 4;
constexpr int bitClockPin = 15;
constexpr int wordSelectPin = 16;
constexpr int audioDataPin = 17;
constexpr int ledPin = 48;
constexpr uint32_t sampleRate = 16000;
constexpr size_t noteFrames = sampleRate / 4;
constexpr size_t fadeFrames = sampleRate / 100;
constexpr unsigned long debounceMs = 25;

I2SClass audio;
int16_t frames[noteFrames][2];
int32_t wideFrames[noteFrames][2];
bool lastReading = HIGH;
bool stableState = HIGH;
unsigned long changedAt = 0;

bool playPhrase(bool wide, int peak) {
  audio.setPins(bitClockPin, wordSelectPin, audioDataPin);
  const auto bits = wide ? I2S_DATA_BIT_WIDTH_32BIT : I2S_DATA_BIT_WIDTH_16BIT;
  if (!audio.begin(I2S_MODE_STD, sampleRate, bits, I2S_SLOT_MODE_STEREO)) {
    audio.end();
    return false;
  }
  constexpr int notes[] = {523, 659, 784, 1047, 784, 659, 784, 1047};
  constexpr size_t duration = noteFrames - sampleRate / 40;
  Serial.printf("MELODY bits=%d peak=%d\n", int(bits), peak);
  for (int frequency : notes) {
    const float step = 6.28318530718f * frequency / sampleRate;
    for (size_t i = 0; i < duration; ++i) {
      const size_t edge = min(i, duration - 1 - i);
      const float gain = float(min(edge, fadeFrames)) / fadeFrames;
      frames[i][0] = frames[i][1] = int16_t(peak * gain * sinf(step * i));
      wideFrames[i][0] = wideFrames[i][1] = int32_t(frames[i][0]) * 65536;
    }
    // The last 25 ms of each note stay silent.
    const size_t bytes = wide ? sizeof(wideFrames) : sizeof(frames);
    const size_t written = wide ? audio.write(wideFrames, bytes) : audio.write(frames, bytes);
    if (written != bytes) {
      audio.end();
      return false;
    }
  }
  delay(120);
  audio.end();
  return true;
}

void playNextLevel() {
  static size_t level = 0;
  constexpr int peaks[] = {3000, 6000, 12000, 20000, 26214, 32767};
  constexpr uint8_t colors[][3] = {{0,0,15}, {0,15,0}, {18,7,0}, {14,0,14}, {0,16,16}, {14,14,14}};
  static_assert(sizeof(peaks)/sizeof(peaks[0]) == sizeof(colors)/sizeof(colors[0]));
  rgbLedWrite(ledPin, colors[level][0], colors[level][1], colors[level][2]);
  const bool ok = playPhrase(false, peaks[level]);
  if (ok) level = (level + 1) % (sizeof(peaks) / sizeof(peaks[0]));
  rgbLedWrite(ledPin, ok ? 0 : 15, 0, 0);
  Serial.println(ok ? "MELODY DONE" : "ERR I2S write");
}

void setup() {
  Serial.begin(115200);
  pinMode(buttonPin, INPUT_PULLUP);
  rgbLedWrite(ledPin, 0, 0, 0);
  Serial.println("BUTTON READY");
}

void loop() {
  const bool reading = digitalRead(buttonPin);
  if (reading != lastReading) {
    lastReading = reading;
    changedAt = millis();
  }
  if (reading != stableState && millis() - changedAt >= debounceMs) {
    stableState = reading;
    if (stableState == LOW) {
      playNextLevel();
    }
  }
  delay(1);
}
