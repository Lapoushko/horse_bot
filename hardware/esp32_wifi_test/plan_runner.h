#pragma once

#include <Arduino.h>
#include <cJSON.h>
#include "site_actions.h"

class PlanRunner {
 public:
  static constexpr size_t maxSteps = 16;
  using Report = void (*)(const char *);
  static constexpr uint8_t say = 4, site = 8;
  SiteActions *sites=nullptr;
  SiteActions::Sink siteSink=nullptr;
  SiteActions::Random siteRandom=nullptr;
  bool (*speak)(uint8_t) = nullptr;
  bool (*speaking)() = nullptr;
  void (*silence)() = nullptr;

  struct Plan {
    uint8_t steps[maxSteps] = {};
    uint8_t count = 0;
    uint8_t clip[maxSteps] = {};
    uint8_t slot[maxSteps] = {};
  };

  explicit PlanRunner(int ledPin) : ledPin(ledPin) {}

  static const char *decode(const cJSON *steps, Plan &decoded, const cJSON *clips=nullptr,
                            const cJSON *refs=nullptr, const SiteActions *catalog=nullptr) {
    const int count = cJSON_GetArraySize(steps);
    if (!cJSON_IsArray(steps) || count < 1 || count > int(maxSteps)) {
      return "ERR Expected 1 to 16 steps";
    }
    Plan candidate;
    int speechCount=0,siteCount=0;
    if(refs && (!catalog || !cJSON_IsArray(refs))) return "ERR sites";
    uint8_t used=0;
    if (clips && !cJSON_IsArray(clips)) return "ERR clips";
    for (int i = 0; i < count; ++i) {
      candidate.steps[i] = parseStep(cJSON_GetArrayItem(steps, i));
      if (candidate.steps[i] == 0) {
        return "ERR Invalid step";
      }
      if (candidate.steps[i] & site) {
        if(!catalog || !refs) return "ERR sites";
        const auto *ref=cJSON_GetArrayItem(refs,siteCount++);
        if(!cJSON_IsNumber(ref) || ref->valuedouble!=ref->valueint ||
           !catalog->allowed(ref->valueint)) return "ERR site_unavailable";
        candidate.slot[i]=ref->valueint;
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
    if(refs && siteCount!=cJSON_GetArraySize(refs)) return "ERR sites";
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
      if (step == 0 || (step & ~(dance | blink | say | site)) != 0 ||
          ((step & site) && !candidate.slot[i]) ||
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
    for(unsigned i=0;i<candidate.count;i++){
      if((candidate.steps[i]&site) && (!sites || !siteSink || !siteRandom ||
          !sites->allowed(candidate.slot[i]))) return report("ERR site_unavailable");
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

  bool stop(const char *error="ERR Stopped") {
    if (!active()) {
      return false;
    }
    if ((runningActions & site) && sites) sites->cancel(siteSink);
    if ((runningActions & say) && silence) silence();
    plan.count = 0;
    runningActions = 0;
    setLight(false);
    report(error);
    return true;
  }

  void update(unsigned long now) {
    if (!active()) {
      return;
    }
    const uint32_t elapsed = planElapsedMs(now, stepStartedAt);
    if(runningActions & site){
      switch(sites->poll(now,siteSink)){
        case SiteActions::Waiting: break;
        case SiteActions::Success:
          runningActions &= ~site;
          reportAction("DONE","open_site");
          break;
        case SiteActions::Denied: stop("ERR site_denied"); return;
        case SiteActions::Unavailable: stop("ERR site_unavailable"); return;
        case SiteActions::Timeout: stop("ERR site_timeout"); return;
        default: stop("ERR site_unknown"); return;
      }
    }
    for (const auto &action : actions) {
      if(action.bit==site) continue;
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

  static constexpr Action actions[] = {{"dance", dance, 3000}, {"blink", blink, 1000}, {"say", say, 0}, {"open_site", site, 0}};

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
    if((runningActions & site) && !sites->start(plan.slot[stepIndex],now,siteSink,siteRandom)){
      stop("ERR site_unavailable"); return;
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
