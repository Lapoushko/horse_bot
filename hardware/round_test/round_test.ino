// Toy-ABCDEF. GC9A01 240x240 SPI. VCC=3V3, GND=GND.
#include <SPI.h>
#include <Adafruit_GFX.h>
#include <Adafruit_GC9A01A.h>

constexpr int rst=9, cs=10, dc=13, mosi=11, clk=12;
Adafruit_GC9A01A screen(cs,dc,rst);
GFXcanvas16 face(240,240);

void setup() {
  Serial.begin(115200);
  SPI.begin(clk,-1,mosi,cs);
  screen.begin(20000000);
  screen.setRotation(0);
  if (!face.getBuffer()) {
    Serial.println("Canvas allocation failed");
    while(true) { screen.fillScreen(0xf81f); delay(1000); }
  }
  const uint16_t colors[]={0xf800,0x07e0,0x001f};
  for(auto color:colors) { screen.fillScreen(color); delay(550); }
  Serial.println("GC9A01 animation started");
}

void loop() {
  uint32_t t=millis();
  int blink=abs(int(t%3500)-1750);
  int h=3+min(blink,120)*29/120;
  int x=120+roundf(12*sinf(t*.0016f));
  int y=106+roundf(4*sinf(t*.003f));
  face.fillScreen(0x0044);
  face.drawCircle(120,120,112,0x03b0);
  face.drawCircle(120,120,113,0x03b0);
  face.fillCircle(120+107*cosf(t*.002f),120+107*sinf(t*.002f),5,0xff85);
  for(int side : {-1,1}) {
    int cx=x+side*42;
    face.fillRoundRect(cx-18,y-h,36,2*h,min(h,17),0x57ff);
    if(h>15) face.fillCircle(cx-6,y-h+11,5,0xffff);
    face.fillRoundRect(cx+side*15-10,y+38,21,7,3,0xfb10);
  }
  for(int i=-25;i<=25;i++) face.fillCircle(x+i,y+64-i*i/50,3,0xffff);
  screen.drawRGBBitmap(0,0,face.getBuffer(),240,240);
  delay(3);
}
