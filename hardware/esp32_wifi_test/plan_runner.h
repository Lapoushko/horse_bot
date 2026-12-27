#pragma once

#include <Arduino.h>
#include <cJSON.h>

class PlanRunner {
 public:
  static constexpr size_t maxSteps = 16;
  using Report = void (*)(const char *);
  static constexpr uint8_t say = 4;
  bool (*speak)(uint8_t) = nullptr;
  bool (*speaking)() = nullptr;
  void (*silence)() = nullptr;

  struct Plan {
    uint8_t steps[maxSteps] = {};
    uint8_t count = 0;
    uint8_t clip[maxSteps] = {};
  };

  explicit PlanRunner(int ledPin) : ledPin(ledPin) {}

  static const char *decode(const cJSON *steps, Plan &decoded, const cJSON *clips=nullptr) {
    const int count = cJSON_GetArraySize(steps);
    if (!cJSON_IsArray(steps) || count < 1 || count > int(maxSteps)) {
      return "ERR Expected 1 to 16 steps";
    }
    Plan candidate;
    int speechCount=0;
    uint8_t used=0;
    if (clips && !cJSON_IsArray(clips)) return "ERR clips";
    for (int i = 0; i < count; ++i) {
      candidate.steps[i] = parseStep(cJSON_GetArrayItem(steps, i));
      if (candidate.steps[i] == 0) {
        return "ERR Invalid step";
      }
      if (candidate.steps[i] & say) {
        const auto *id=cJSON_GetArrayItem(clips,speechCount++);
        if (!cJSON_IsNumber(id) || id->valueint<1 || id->valueint>4 ||
            id->valuedouble!=id->valueint || (used & (1<<id->valueint))) return "ERR clips";
        used |= 1<<id->valueint;
        candidate.clip[i]=id->valueint;
      }
    }
    if (clips && speechCount!=cJSON_GetArraySize(clips)) return "ERR clips";
    candidate.count = count;
    decoded = candidate;
    return nullptr;
  }

  static bool valid(const Plan &candidate) {
    if (candidate.count == 0 || candidate.count > maxSteps) {
      return false;
    }
    for (size_t i = 0; i < candidate.count; ++i) {
      const uint8_t step = candidate.steps[i];
      if (step == 0 || (step & ~(dance | blink | say)) != 0 ||
          ((step & say) && !candidate.clip[i])) {
        return false;
      }
    }
    return true;
  }

  void start(const cJSON *steps, unsigned long now, Report report,
             bool legacyBlink = false) {
    Plan candidate;
    if (const char *error = decode(steps, candidate)) {
      report(error);
      return;
    }
    start(candidate, now, report, legacyBlink);
  }

  void start(const Plan &candidate, unsigned long now, Report report,
             bool legacyBlink = false) {
    if (active()) {
      report("ERR Busy");
      return;
    }
    if (!valid(candidate)) {
      report("ERR No valid plan");
      return;
    }
    plan = candidate;
    this->report = report;
    this->legacyBlink = legacyBlink && plan.count == 1 && plan.steps[0] == blink;
    stepIndex = 0;
    if (this->legacyBlink) {
      report("ACK blink");
    } else {
      char message[32];
      snprintf(message, sizeof(message), "ACK steps=%u", unsigned(plan.count));
      report(message);
    }
    startStep(now);
  }

  bool active() const { return plan.count != 0; }
  bool blinking() const { return runningActions & blink; }

  bool stop() {
    if (!active()) {
      return false;
    }
    if ((runningActions & say) && silence) silence();
    plan.count = 0;
    runningActions = 0;
    setLight(false);
    report("ERR Stopped");
    return true;
  }

  void update(unsigned long now) {
    if (!active()) {
      return;
    }
    const unsigned long elapsed = now - stepStartedAt;
    for (const auto &action : actions) {
      const unsigned long duration = legacyBlink ? 500 : action.durationMs;
      if ((runningActions & action.bit) &&
          (action.bit == say ? !speaking() : elapsed >= duration)) {
        runningActions &= ~action.bit;
        reportAction("DONE", action.name);
      }
    }
    setLight((runningActions & blink) && (legacyBlink || elapsed / 250 % 2 == 0));
    if (runningActions != 0) {
      return;
    }
    if (++stepIndex < plan.count) {
      startStep(now);
    } else {
      plan.count = 0;
      report(legacyBlink ? "DONE blink" : "PLAN DONE");
    }
  }

 private:
  static constexpr uint8_t dance = 1;
  static constexpr uint8_t blink = 2;

  struct Action {
    const char *name;
    uint8_t bit;
    unsigned long durationMs;
  };

  static constexpr Action actions[] = {{"dance", dance, 3000}, {"blink", blink, 1000}, {"say", say, 0}};

  static uint8_t parseStep(const cJSON *step) {
    if (!cJSON_IsArray(step)) {
      return 0;
    }
    uint8_t mask = 0;
    const cJSON *item = nullptr;
    cJSON_ArrayForEach(item, step) {
      if (!cJSON_IsString(item)) {
        return 0;
      }
      uint8_t bit = 0;
      for (const auto &action : actions) {
        if (strcmp(item->valuestring, action.name) == 0) {
          bit = action.bit;
          break;
        }
      }
      if (bit == 0 || (mask & bit)) {
        return 0;
      }
      mask |= bit;
    }
    return mask;
  }

  void setLight(bool on) {
    if (on != lightOn) {
      const bool white=on && speaking && speaking();
      rgbLedWrite(ledPin, white?32:0, on ? 32 : 0, white?32:0);
      lightOn = on;
    }
  }

  void reportAction(const char *event, const char *action) const {
    if (!legacyBlink) {
      char message[64];
      snprintf(message, sizeof(message), "%s step=%u action=%s",
               event, unsigned(stepIndex + 1), action);
      report(message);
    }
  }

  void startStep(unsigned long now) {
    runningActions = plan.steps[stepIndex];
    if ((runningActions & say) && (!speak || !speaking || !speak(plan.clip[stepIndex]))) {
      stop();
      return;
    }
    stepStartedAt = now;
    setLight(runningActions & blink);
    for (const auto &action : actions) {
      if (runningActions & action.bit) {
        reportAction("START", action.name);
      }
    }
  }

  const int ledPin;
  Plan plan;
  size_t stepIndex = 0;
  uint8_t runningActions = 0;
  unsigned long stepStartedAt = 0;
  Report report = nullptr;
  bool legacyBlink = false;
  bool lightOn = false;
};
