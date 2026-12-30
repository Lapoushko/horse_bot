#pragma once

#include <ESP_I2S.h>
#include "pcm_ring.h"
#include "local_wake.h"
#include <esp_heap_caps.h>
#include <mbedtls/base64.h>

class ToyMicrophone {
 public:
  using Reply = void (*)(const char *);

  bool hasRecording() const { return samples!=0; }
  bool active() const { return recording; }
  unsigned long id() const { return recordingId; }
  void abortRecord() {
    automatic=false;
    if (!recording) return;
    input.end();
    recording = echoOnStop = false;
    samples = 0;
    state = "idle";
    resetLevels();
  }
  bool playing() const { return playback; }
  int facePeak=0;
  // Board-specific output ceiling, downstream of volume/EQ and the face meter.
  // Full-amplitude phone replies reset this USB-powered prototype.
  static constexpr int outputPercent=80;
  bool busy() const { return recording || playback; }
  bool armed() const { return buttonArmed; }
  uint8_t volume = 83;
  uint8_t eq = 1;
  bool dialog = false;
  PcmRing ring;
  bool speaking() const { return speech || (playback && ring.data); }
  bool startStream() {
    play([](const char*){},false,true);
    return playback;
  }
  // Takes ownership only when I2S has started.
  bool speak(int16_t *data, size_t count) {
    if (busy() || !count) return false;
    play([](const char *) {}, false, true);
    if (!playback) return false;
    speech = data;
    speechSize = count;
    return true;
  }
  bool hasSignal() const { return pcmMin < pcmMax; }

  void makeTestTone(Reply reply) {
    if (busy()) {
      reply("MIC ERR invalid_or_busy");
      return;
    }
    if (!allocate(reply)) {
      return;
    }
    constexpr int16_t sine[] = {0, 4592, 8485, 11087, 12000, 11087, 8485, 4592,
                                0, -4592, -8485, -11087, -12000, -11087, -8485, -4592};
    resetLevels();
    nextId();
    samples = rate / 2;
    for (size_t i = 0; i < samples; ++i) {
      const int fade = min(min(i, samples - 1 - i), size_t(160));
      const int16_t sample = sine[i % (sizeof(sine) / sizeof(sine[0]))] * fade / 160;
      pcm[i] = sample;
      pcmMin = min(pcmMin, sample);
      pcmMax = max(pcmMax, sample);
    }
    state = "ready";
    status(reply);
  }

  const uint8_t *completedPcm(unsigned long id, size_t &bytes) const {
    bytes = 0;
    if (recording || id != recordingId || samples == 0 || strcmp(state, "error") == 0) {
      return nullptr;
    }
    bytes = samples * sizeof(int16_t);
    return reinterpret_cast<const uint8_t *>(pcm);
  }

  static void wavHeader(uint8_t (&header)[44], size_t bytes) {
    memcpy(header, "RIFF\0\0\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0"
                   "\0\0\0\0\0\0\0\0\x02\0\x10\0data\0\0\0\0", sizeof(header));
    const uint32_t values[] = {uint32_t(bytes + 36), rate, rate * 2, uint32_t(bytes)};
    const size_t offsets[] = {4, 24, 28, 40};
    for (size_t field = 0; field < 4; ++field) {
      for (size_t byte = 0; byte < 4; ++byte) {
        header[offsets[field] + byte] = uint8_t(values[field] >> (8 * byte));
      }
    }
  }

  LocalWake wake;
  bool monitoring=false, automatic=false;
  void pauseWake(){
    if(monitoring){input.end();monitoring=false;wake.reset();}
  }
  void disableWake(){
    pauseWake();
    if(automatic)abortRecord();
    wake.clear();
  }
  void monitor(bool idle,Reply reply){
    if(!idle || !wake.enabled || !buttonArmed || busy()){
      pauseWake();return;
    }
    if(!monitoring){
      if(!openInput()){wake.clear();reply("WAKE ERR input");return;}
      monitoring=true;wake.reset();lastSampleAt=millis();
    }
    Frame frames[128];
    for(int k=0;k<4;k++){
      size_t bytes=0;
      auto err=i2s_channel_read(input.rxChan(),frames,sizeof(frames),&bytes,1);
      if((err!=ESP_OK && err!=ESP_ERR_TIMEOUT) || bytes%sizeof(Frame) ||
         (!bytes && millis()-lastSampleAt>500)){
        disableWake();reply("WAKE ERR input");return;
      }
      if(!bytes)return;
      lastSampleAt=millis();
      size_t count=bytes/sizeof(Frame);
      for(size_t i=0;i<count;i++){
        int32_t a=frames[i].left/131072,b=frames[i].right/131072;
        if(!wake.listen(abs(a)>abs(b)?a:b))continue;
        if(!allocate(reply)){disableWake();return;}
        monitoring=false;automatic=true;wake.beginCommand();
        samples=0;resetLevels();nextId();recording=true;state="recording";
        echoOnStop=false;
        reply("WAKE HIT");status(reply);
        append(frames+i+1,count-i-1);
        return;
      }
      if(bytes<sizeof(frames))return;
    }
  }

  void update(Reply reply) {
    if (playback) {
      playBlock(reply);
      return;
    }
    if (!recording) {
      return;
    }

    Frame frames[128];
    for (unsigned block = 0; block < 4; ++block) {
      const size_t count = min(capacity - samples, sizeof(frames) / sizeof(Frame));
      size_t bytesRead = 0;
      const esp_err_t result = i2s_channel_read(input.rxChan(), frames,
                                               count * sizeof(Frame), &bytesRead, 1);
      if ((result != ESP_OK && result != ESP_ERR_TIMEOUT) || bytesRead % sizeof(Frame)) {
        finish("error");
        status(reply);
        return;
      }
      size_t from=samples;
      append(frames, bytesRead / sizeof(Frame));
      if(automatic)for(;from<samples;from++){
        auto end=wake.command(pcm[from]);
        if(end==LocalWake::Empty){abortRecord();reply("WAKE TIMEOUT");return;}
        if(end==LocalWake::Complete){stop(reply);return;}
      }
      if (bytesRead != 0) {
        lastSampleAt = millis();
      }
      if (samples == capacity || millis() - lastSampleAt >= 500) {
        finish(samples == capacity ? "full" : "error");
        status(reply);
        return;
      }
      if (bytesRead != count * sizeof(Frame)) {
        return;
      }
    }
  }

  void toggle(Reply reply) {
    if (recording) {
      stop(reply);
    } else {
      start(reply);
      echoOnStop = recording && !dialog;
    }
  }

  void stop(Reply reply) {
    if (recording) {
      finish("ready");
    }
    status(reply);
  }

  bool command(const char *line, Reply reply, bool overBle = false) {
    if (strcmp(line, "MIC") != 0 && strncmp(line, "MIC ", 4) != 0) {
      return false;
    }
    if (strcmp(line, "MIC ARM") == 0 || strcmp(line, "MIC DISARM") == 0) {
      buttonArmed = strcmp(line, "MIC ARM") == 0;
      status(reply);
    } else if (strcmp(line, "MIC PLAY") == 0) {
      play(reply);
    } else if (strcmp(line, "MIC START") == 0) {
      start(reply);
    } else if (strcmp(line, "MIC STOP") == 0) {
      stop(reply);
    } else if (strcmp(line, "MIC STATUS") == 0) {
      status(reply);
    } else if (strcmp(line, "MIC LEVEL") == 0) {
      char levels[112];
      snprintf(levels, sizeof(levels), "MIC LEVEL left=%u right=%u pcm=%d:%d raw=%lu:%lu",
               unsigned(leftPeak), unsigned(rightPeak), int(pcmMin), int(pcmMax),
               rawLeftRange, rawRightRange);
      reply(levels);
    } else if (strcmp(line, "MIC CLEAR") == 0 && !recording) {
      stopPlayback();
      free(pcm);
      pcm = nullptr;
      samples = capacity = 0;
      resetLevels();
      state = "idle";
      status(reply);
    } else if (strncmp(line, "MIC READ ", 9) == 0) {
      readChunk(line + 9, reply, overBle);
    } else {
      reply("MIC ERR invalid_or_busy");
    }
    return true;
  }

  void playMelody(Reply reply) {
    play(reply, true);
  }

  void stopPlayback() {
    if (playback) {
      finishWrite(portMAX_DELAY);
      // Keep TX allocated between phrases. Natural completion already
      // drains DMA with silence. Flush on cancellation before going idle.
      if(!writeOK) {
        output.end();
        txReady=false;
      } else if(!drained) {
        memset(frame,0,sizeof(frame));
        for(unsigned i=0;i<13 && writeOK;i++) {
          submit(sizeof(frame));
          finishWrite(portMAX_DELAY);
        }
      }
      playback = false;
      free(speech);
      speech = nullptr;
    }
  }

  // Playback diagnostics: number of samples rendered by the last/active clip.
  size_t playbackPosition() const { return position; }
  size_t playbackLength() const { return speech ? speechSize : samples; }

 private:
  // Only this worker writes I2S. The loop owns PCM, filters and protocol.
  TaskHandle_t writer=nullptr;
  SemaphoreHandle_t completed=nullptr;
  int16_t frame[160][2]={};
  size_t pendingBytes=0;
  bool pending=false, writeOK=true, txReady=false, drained=false;
  static void audioWorker(void *arg) {
    auto &m=*static_cast<ToyMicrophone*>(arg);
    for(;;) {
      ulTaskNotifyTake(pdTRUE,portMAX_DELAY);
      size_t written=0;
      m.writeOK=i2s_channel_write(m.output.txChan(),m.frame,m.pendingBytes,&written,100)==ESP_OK &&
                written==m.pendingBytes;
      xSemaphoreGive(m.completed);
    }
  }
  bool ensureWorker() {
    if(writer) return true;
    if(!completed) completed=xSemaphoreCreateBinary();
    return completed && xTaskCreatePinnedToCore(audioWorker,"toy-i2s",4096,this,3,&writer,1)==pdPASS;
  }
  bool finishWrite(TickType_t wait) {
    if(!pending) return true;
    if(xSemaphoreTake(completed,wait)!=pdTRUE) return false;
    pending=false;
    return true;
  }
  void submit(size_t bytes) {
    pendingBytes=bytes;
    pending=true;
    xTaskNotifyGive(writer);
  }
  static constexpr size_t rate = 16000;

  static constexpr size_t noteFrames = rate / 4;
  static constexpr int notes[] = {523, 659, 784, 1047, 784, 659, 784, 1047};

  static int16_t melodySample(size_t index) {
    const size_t note = index / noteFrames;
    const size_t frame = index % noteFrames;
    const size_t duration = noteFrames - 400;
    if (frame >= duration) {
      return 0;
    }
    const float envelope = min(min(frame, duration - frame), size_t(160)) / 160.0f;
    const int peak = min(22000, 4000 + int(note) * 3000);
    return int16_t(peak * envelope * sinf(6.2831853f * notes[note] * frame / rate));
  }

  void play(Reply reply, bool melody = false, bool external = false) {
    if (busy()) {
      reply("MIC ERR invalid_or_busy");
      return;
    }
    if (!melody && !external && (!samples || !hasSignal() || strcmp(state, "error") == 0)) {
      reply("MIC ERR no_signal");
      return;
    }
    if(!ensureWorker()) return reply("MIC ERR speaker_init");
    writeOK=true;
    drained=false;
    if(!txReady) output.setPins(15, 16, 17);
    if (!txReady && !output.begin(I2S_MODE_STD, rate, I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_STEREO)) {
      output.end();
      reply("MIC ERR speaker_init");
      return;
    }
    txReady=true;
    position = 0;
    level = volume / 100.f;
    pendingPeak = 0;
    voiceGain = 1.85f;
    memset(pendingVoice, 0, sizeof(pendingVoice));
    ramp = 0;
    highPass = {};
    lowPass = {};
    playingMelody = melody;
    playback = true;
    reply("MIC PLAYING");
  }

  // Second-order Butterworth sections at 16 kHz, transposed direct form II.
  struct Section {
    float z1 = 0, z2 = 0;
    float apply(float x, float b, float b1, float a1, float a2) {
      const float y = b*x + z1;
      z1 = b1*x - a1*y + z2;
      z2 = b*x - a2*y;
      return y;
    }
  };
  Section highPass, lowPass;

  float filterVoice(float x) {
    static_assert(rate == 16000, "Recalculate voice filters for new rate");
    if (eq == 1) { // 180 Hz to 5500 Hz
      x = highPass.apply(x, .95124542f, -1.90249084f, -1.90011242f, .90486927f);
      return lowPass.apply(x, .48980830f, .97961660f, .69973803f, .25949518f);
    }
    if (eq == 2) { // 320 Hz to 4000 Hz
      x = highPass.apply(x, .91496914f, -1.82993829f, -1.82269493f, .83718165f);
      return lowPass.apply(x, .29289322f, .58578644f, 0, .17157288f);
    }
    return x;
  }

  float level=0;
  unsigned ramp=0;
  // Hold 10 ms so the gain can fall BEFORE a loud syllable. The existing
  // 125 ms DMA silence flushes this block even for a short final phrase.
  float pendingVoice[160], nextVoice[160], pendingPeak=0, voiceGain=1.85f;
  void renderVoice(float peak) {
    const float largest = max(pendingPeak, peak);
    const float target = largest > 0 ? min(1.85f, 21000.f / largest) : 1.85f;
    const float endGain = min(target, voiceGain + .05f*(target-voiceGain));
    for (unsigned i=0; i<160; ++i) {
      const float gain = voiceGain + (endGain-voiceGain)*((i+1)/160.f);
      frame[i][0]=frame[i][1]=int16_t(lroundf(pendingVoice[i]*gain));
    }
    memcpy(pendingVoice,nextVoice,sizeof(pendingVoice));
    pendingPeak=peak;
    voiceGain=endGain;
  }
  void playBlock(Reply reply) {
    if(!finishWrite(0)) return;
    // Pad the tail with silence so queued DMA frames finish before end().
    constexpr size_t melodyFrames = noteFrames * (sizeof(notes) / sizeof(notes[0]));
    const size_t length = ring.data ? ring.total/2 : speech ? speechSize : playingMelody ? melodyFrames : samples;
    const size_t total = length + rate / 8;
    const size_t count = min(total - position, size_t(160));
    if(!writeOK || position==total) {
      drained=position==total;
      if(ring.data) Serial.printf("TRACE drained=%u pos=%u\n",unsigned(drained),unsigned(position));
      const bool external=speaking();
      stopPlayback();
      if(!writeOK) reply(external?"AUDIO ERR speaker_write":"MIC ERR speaker_write");
      else reply(external?"AUDIO DONE":"MIC PLAYED");
      return;
    }
    auto &stereo=frame;
    memset(stereo,0,sizeof(frame));
    const bool voice=speaking();
    float peak=0;
    if(voice) memset(nextVoice,0,sizeof(nextVoice));
    if(ring.data && ring.received<ring.total &&
       (ring.paused ? !ring.ready() : ring.received-ring.consumed<640)) {
      if(!ring.paused) reply("STREAM BUFFERING");
      ring.paused=true;
      ramp=0;
      highPass={}; lowPass={};
      if(voice) renderVoice(0);
      submit(sizeof(frame));
      return;
    }
    ring.paused=false;
    constexpr size_t fadeFrames = rate / 100; // 10 ms, removes DAC edge clicks
    for (size_t i = 0; i < count && position + i < length; ++i) {
      const size_t index = position + i;
      const int scaled = ring.data ? ring.sample(index) : speech ? speech[index] : playingMelody ? melodySample(index)
                         : int(lroundf(pcm[index] * playbackGain));
      const float filteredSample = playingMelody ? float(scaled) : filterVoice(scaled);
      size_t tail=length-index-1;
      if(ring.data && ring.received<ring.total && ring.received-ring.consumed<960)
        tail=count-i-1;
      float envelope=float(min(size_t(ramp),tail))/fadeFrames;
      if(ramp<fadeFrames) ++ramp;
      if(!tail) ramp=0;
      level+=constrain(volume/100.f-level,-0.00625f,0.00625f);
      float x=filteredSample*level*envelope;
      if(voice) {
        nextVoice[i]=x;
        peak=max(peak,fabsf(x));
        continue;
      }
      float excess=fabsf(x)-24000.f;
      if(excess>0) x=copysignf(24000.f+6000.f*excess/(6000.f+excess),x);
      const int sample = int(lroundf(x));
      const int value = constrain(sample, -32767, 32767);
      stereo[i][0] = stereo[i][1] = value;
    }
    if(voice) renderVoice(peak);
    for(size_t i=0;i<count;i++) facePeak=max(facePeak,abs(int(frame[i][0])));
    for(size_t i=0;i<count;i++)
      frame[i][0]=frame[i][1]=int(frame[i][0])*outputPercent/100;
    const size_t bytes = count * sizeof(stereo[0]);
    submit(bytes);
    position += count;
    if(ring.data) ring.consumed=2*min(position,length);
  }

  struct Frame {
    int32_t left;
    int32_t right;
  };

  void append(const Frame *frames, size_t count) {
    if (count == 0) {
      return;
    }
    Frame low = frames[0];
    Frame high = frames[0];
    for (size_t i = 0; i < count; ++i) {
      low.left = min(low.left, frames[i].left);
      high.left = max(high.left, frames[i].left);
      low.right = min(low.right, frames[i].right);
      high.right = max(high.right, frames[i].right);
    }
    const unsigned long leftRange = int64_t(high.left) - low.left;
    const unsigned long rightRange = int64_t(high.right) - low.right;
    rawLeftRange = max(rawLeftRange, leftRange);
    rawRightRange = max(rawRightRange, rightRange);
    leftPeak = max(leftPeak, uint32_t(max(abs(low.left / 65536), abs(high.left / 65536))));
    rightPeak = max(rightPeak, uint32_t(max(abs(low.right / 65536), abs(high.right / 65536))));

    // A single CU21 drives one I2S slot, selected by its L/R pin.
    const bool useRight = rightRange > leftRange;
    for (size_t i = 0; i < count; ++i) {
      const int32_t raw = useRight ? frames[i].right : frames[i].left;
      // Remove slow offsets before quantization. Leave headroom for transients.
      const float inputSample = raw / 131072.0f;
      baseline += 0.045f * (inputSample - baseline);
      const float high = inputSample - baseline;
      slow += 0.045f * (high - slow);
      filtered += 0.75f * (high - slow - filtered);
      const int16_t sample = int16_t(constrain(filtered, -32768.0f, 32767.0f));
      if (samples == 0) {
        pcmMin = pcmMax = sample;
      } else {
        pcmMin = min(pcmMin, sample);
        pcmMax = max(pcmMax, sample);
      }
      pcm[samples++] = sample;
      facePeak=max(facePeak,abs(int(sample)));
    }
  }

  bool allocate(Reply reply) {
    if (pcm == nullptr) {
      capacity = rate * 120;
      pcm = static_cast<int16_t *>(heap_caps_malloc(capacity * sizeof(int16_t),
                                                     MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
      if (pcm == nullptr) {
        capacity = rate;
        pcm = static_cast<int16_t *>(malloc(capacity * sizeof(int16_t)));
      }
      if (pcm == nullptr) {
        capacity = 0;
        reply("MIC ERR memory");
        return false;
      }
    }
    return true;
  }

  void resetLevels() {
    baseline = slow = filtered = 0;
    playbackGain = 0.25f;
    leftPeak = rightPeak = 0;
    rawLeftRange = rawRightRange = 0;
    pcmMin = pcmMax = 0;
  }

  void nextId() {
    if (++recordingId == 0) {
      ++recordingId;
    }
  }

  bool openInput(){
    input.setPins(5, 6, -1, 8);
    if(input.begin(I2S_MODE_STD, rate, I2S_DATA_BIT_WIDTH_32BIT, I2S_SLOT_MODE_STEREO))return true;
    input.end();return false;
  }
  void start(Reply reply) {
    pauseWake();
    stopPlayback();
    echoOnStop = false;
    if (recording) {
      status(reply);
      return;
    }
    if (!allocate(reply)) {
      return;
    }
    // Arduino I2S arguments are BCLK, WS, DOUT and DIN.
    if (!openInput()) {
      reply("MIC ERR i2s_init");
      return;
    }
    samples = 0;
    resetLevels();
    nextId();
    lastSampleAt = millis();
    recording = true;
    state = "recording";
    status(reply);
  }

  void finish(const char *result) {
    automatic=false;
    input.end();
    recording = false;
    state = result;
    // Normalize only local playback. Limit gain on quiet recordings.
    const int peak = max(abs(int(pcmMin)), abs(int(pcmMax)));
    playbackGain = min(16.0f, 32767.0f / max(1, peak));
    if (echoOnStop && strcmp(result, "error") != 0) {
      play([](const char *message) { Serial.println(message); });
    }
    echoOnStop = false;
  }

  void status(Reply reply) const {
    char line[112];
    snprintf(line, sizeof(line), "MIC %s id=%lu armed=%u rate=%u samples=%u capacity=%u",
             state, recordingId, unsigned(buttonArmed), unsigned(rate),
             unsigned(samples), unsigned(capacity));
    reply(line);
  }

  void readChunk(const char *request, Reply reply, bool overBle) const {
    char *end = nullptr;
    const unsigned long id = strtoul(request, &end, 10);
    if (*request < '0' || *request > '9' || *end != ' ' || id != recordingId) {
      reply("MIC ERR recording_id");
      return;
    }
    const char *offsetText = end + 1;
    const unsigned long offset = strtoul(offsetText, &end, 10);
    if (*offsetText < '0' || *offsetText > '9' || *end != '\0' || offset > samples) {
      reply("MIC ERR offset");
      return;
    }
    if (recording || samples == 0) {
      reply("MIC ERR no_completed_audio");
      return;
    }
    if (offset == samples) {
      reply("MIC EOF");
      return;
    }
    const size_t count = min(samples - size_t(offset), size_t(overBle ? 36 : 192));
    unsigned char encoded[513];
    size_t encodedSize = 0;
    if (mbedtls_base64_encode(encoded, sizeof(encoded), &encodedSize,
                              reinterpret_cast<const unsigned char *>(pcm + offset),
                              count * sizeof(int16_t)) != 0) {
      reply("MIC ERR encoding");
      return;
    }
    char line[544];
    snprintf(line, sizeof(line), "MIC DATA %lu %lu %.*s", id, offset, int(encodedSize),
             reinterpret_cast<const char *>(encoded));
    reply(line);
  }

  I2SClass input;
  I2SClass output;
  int16_t *speech = nullptr;
  size_t speechSize = 0;
  size_t position = 0;
  bool playback = false;
  bool playingMelody = false;
  bool echoOnStop = false;
  int16_t *pcm = nullptr;
  size_t capacity = 0;
  size_t samples = 0;
  unsigned long lastSampleAt = 0;
  unsigned long recordingId = 0;
  uint32_t leftPeak = 0;
  uint32_t rightPeak = 0;
  unsigned long rawLeftRange = 0;
  unsigned long rawRightRange = 0;
  int16_t pcmMin = 0;
  float baseline = 0;
  float slow = 0;
  float filtered = 0;
  float playbackGain = 0.25f;
  int16_t pcmMax = 0;
  const char *state = "idle";
  bool buttonArmed = true;
  bool recording = false;
};
