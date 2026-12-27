#include <cJSON.h>

constexpr int buttonPin = 4;
constexpr int rgbLedPin = 48;
constexpr unsigned long debounceMs = 25;
constexpr unsigned long blinkHalfPeriodMs = 250;
constexpr size_t maxSteps = 16;
constexpr uint8_t dance = 1;
constexpr uint8_t blink = 2;
constexpr uint8_t buttonPlan[] = {dance | blink, blink};

struct DemoAction {
  const char *name;
  uint8_t bit;
  unsigned long durationMs;
};

constexpr DemoAction actions[] = {{"dance", dance, 3000}, {"blink", blink, 1000}};

bool lastReading = HIGH;
bool stableState = HIGH;
unsigned long changedAt = 0;
unsigned long pressCount = 0;

char command[512] = {};
size_t commandLength = 0;
bool commandTooLong = false;

uint8_t plan[maxSteps] = {};
size_t stepCount = 0;
size_t stepIndex = 0;
bool planFromUsb = false;
uint8_t runningActions = 0;
unsigned long stepStartedAt = 0;
bool blinkLightOn = false;

uint8_t parseStep(const cJSON *step) {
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

void setBlinkLight(bool on) {
  if (on != blinkLightOn) {
    rgbLedWrite(rgbLedPin, 0, on ? 32 : 0, 0);
    blinkLightOn = on;
  }
}

void startStep() {
  runningActions = plan[stepIndex];
  stepStartedAt = millis();
  setBlinkLight(runningActions & blink);
  for (const auto &action : actions) {
    if (runningActions & action.bit) {
      Serial.printf("%sSTART step=%u action=%s\n", planFromUsb ? "" : "BUTTON ",
                    unsigned(stepIndex + 1), action.name);
    }
  }
}

void beginPlan(size_t count, bool fromUsb) {
  stepCount = count;
  stepIndex = 0;
  planFromUsb = fromUsb;
  if (fromUsb) {
    Serial.printf("ACK steps=%u\n", unsigned(stepCount));
  }
  startStep();
}

void startPlan(const char *json) {
  if (stepCount != 0) {
    Serial.println("ERR Busy");
    return;
  }

  cJSON *request = cJSON_ParseWithOpts(json, nullptr, true);
  const cJSON *steps = cJSON_GetObjectItemCaseSensitive(request, "steps");
  const int count = cJSON_GetArraySize(steps);
  if (!cJSON_IsArray(steps) || count < 1 || count > int(maxSteps)) {
    cJSON_Delete(request);
    Serial.println("ERR Expected 1 to 16 steps");
    return;
  }

  for (int i = 0; i < count; ++i) {
    plan[i] = parseStep(cJSON_GetArrayItem(steps, i));
    if (plan[i] == 0) {
      cJSON_Delete(request);
      Serial.println("ERR Invalid step: use dance or blink once each");
      return;
    }
  }
  cJSON_Delete(request);
  beginPlan(count, true);
}

void updatePlan() {
  if (stepCount == 0) {
    return;
  }
  const unsigned long elapsed = millis() - stepStartedAt;
  for (const auto &action : actions) {
    if ((runningActions & action.bit) && elapsed >= action.durationMs) {
      runningActions &= ~action.bit;
      Serial.printf("%sDONE step=%u action=%s\n", planFromUsb ? "" : "BUTTON ",
                    unsigned(stepIndex + 1), action.name);
    }
  }
  setBlinkLight((runningActions & blink) && elapsed / blinkHalfPeriodMs % 2 == 0);
  if (runningActions != 0) {
    return;
  }
  if (++stepIndex < stepCount) {
    startStep();
  } else {
    stepCount = 0;
    Serial.println(planFromUsb ? "PLAN DONE" : "BUTTON PLAN DONE");
  }
}

void readCommand() {
  // Read one byte at a time so an unfinished command never delays the button.
  const int byte = Serial.read();
  if (byte < 0) {
    return;
  }

  if (byte == '\r' || byte == '\n') {
    if (commandTooLong) {
      Serial.println("ERR Command too long");
    } else if (commandLength > 0) {
      command[commandLength] = '\0';
      if (strcmp(command, "PING") == 0) {
        Serial.println("PONG");
      } else {
        startPlan(command);
      }
    }
    commandLength = 0;
    commandTooLong = false;
  } else if (commandLength < sizeof(command) - 1) {
    command[commandLength++] = static_cast<char>(byte);
  } else {
    commandTooLong = true;
  }
}

void setup() {
  Serial.begin(115200);
  pinMode(buttonPin, INPUT_PULLUP);
  rgbLedWrite(rgbLedPin, 0, 0, 0);
  Serial.println("Ready. Presses: 0");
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
      ++pressCount;
      Serial.print("Presses: ");
      Serial.println(pressCount);
      if (stepCount == 0) {
        memcpy(plan, buttonPlan, sizeof(buttonPlan));
        beginPlan(sizeof(buttonPlan), false);
      }
    }
  }
  readCommand();
  updatePlan();
  delay(1);
}
