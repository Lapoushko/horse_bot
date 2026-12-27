constexpr int buttonPin = 4;
constexpr unsigned long debounceMs = 25;
bool lastReading = HIGH;
bool stableState = HIGH;
unsigned long changedAt = 0;
unsigned long pressCount = 0;

void setup() {
  Serial.begin(115200);
  pinMode(buttonPin, INPUT_PULLUP);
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
    }
  }
  delay(1);
}
