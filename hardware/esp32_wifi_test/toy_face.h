#pragma once
#include <SPI.h>
#include <Adafruit_GFX.h>
#include <Adafruit_GC9A01A.h>
#include <atomic>

namespace ToyFace {
// Same state numbers as the status LED. Only the display task touches SPI.
enum Mode { Idle, Listen, Talk, Think, Pair, Receive, Update };
static std::atomic<int> mode{Idle}, meter{0};
static std::atomic<bool> preview{false};
static Adafruit_GC9A01A lcd(10,13,9);
static constexpr uint16_t white=0xffff, pink=0xfaf2, dark=0x0846;
static constexpr uint16_t colors[]={0x56ff,0xfb2e,0x5ff6,0xff88,0xc45f,0x445f,0xa65f};

// Two eyes or one 96x48 expression. Only one tile in RAM.
class Tile final : public Adafruit_GFX {
 public:
  static constexpr int W=96,H=48;
  alignas(4) uint16_t pixels[W*H];
  Tile():Adafruit_GFX(W,H){}
  void drawPixel(int16_t x,int16_t y,uint16_t c) override {
    if(unsigned(x)<W && unsigned(y)<H) pixels[y*W+x]=c;
  }
  void clear(){ for(auto &p:pixels) p=dark; }
  void show(int y){ lcd.drawRGBBitmap(72,y,pixels,W,H); }
};
static Tile tile;

static void eyes(int s,bool closed){
  tile.clear();
  for(int x:{25,71}){
    if(closed) tile.fillRoundRect(x-14,21,28,6,3,colors[s]);
    else if(s==Pair){
      tile.fillCircle(x-7,18,9,pink);
      tile.fillCircle(x+7,18,9,pink);
      tile.fillTriangle(x-15,22,x+15,22,x,39,pink);
    }else{
      int h=s==Listen?22:19;
      tile.fillRoundRect(x-14,24-h,28,2*h,13,colors[s]);
      int y=s==Think?17:24;
      tile.fillCircle(x,y,10,dark);
      tile.fillCircle(x-4,y-4,4,white);
      tile.fillCircle(x+4,y+3,2,white);
    }
  }
  tile.show(76);
}
static void expression(int s,int phase){
  tile.clear();
  if(s==Listen){
    for(int i=-3;i<=3;i++){
      int h=3+phase*(4-abs(i));
      tile.fillRoundRect(44+12*i,24-h,8,h*2,4,colors[s]);
    }
  }else if(s==Think || s==Receive || s==Update){
    for(int i=0;i<3;i++)
      tile.fillCircle(24+24*i,24,i==phase?8:4,i==phase?white:colors[s]);
  }else if(s==Talk && phase){
    int h=4+4*phase;
    tile.fillRoundRect(28,24-h,40,2*h,h,pink);
    tile.fillRoundRect(32,28-h,32,2*h-8,h-4,dark);
    if(phase>=2) tile.fillRoundRect(38,16+h,20,6,3,pink);
  }else{
    for(int i=-18;i<=18;i++) tile.fillCircle(48+i,29-i*i/36,2,white);
  }
  tile.show(138);
}
static void task(void*) {
  SPI.begin(12,-1,11,10);
  lcd.begin(20000000);
  lcd.fillScreen(dark);
  lcd.drawCircle(120,120,110,0x31ad);
  for(int x:{65,175}) lcd.fillRoundRect(x-10,126,20,7,3,pink);
  Serial.println("FACE ready");
  int prev=-1,phase=-1,energy=0;
  bool closed=false;
  uint32_t since=0,demo=0;
  for(;;){
    uint32_t now=millis();
    int s=mode.load(),v=meter.exchange(0);
    if(preview.exchange(false)) demo=now;
    if(s!=Idle || now-demo>=15000) demo=0;
    if(demo){
      const int sequence[]={Listen,Think,Receive,Talk,Pair};
      s=sequence[(now-demo)/3000];
      v=abs(int(now/10%400)-200);
    }
    bool changed=prev!=s;
    if(changed){
      prev=s; since=now; energy=0; phase=-1;
      Serial.printf("FACE %d\n",s);
    }
    uint32_t elapsed=now-since;
    bool blink=s==Idle && elapsed%4000>=3800;
    if(changed || blink!=closed){ closed=blink; eyes(s,closed); }
    energy=max(v,energy/2);
    int next=0;
    if(s==Listen || s==Talk)
      next=energy<6?0:energy<36?1:energy<96?2:energy<160?3:4;
    else if(s==Think || s==Receive || s==Update)
      next=(elapsed/400)%3;
    if(next!=phase){ phase=next; expression(s,phase); }
    vTaskDelay(pdMS_TO_TICKS(100));
  }
}
static void begin(){
  if(xTaskCreatePinnedToCore(task,"toy-face",5120,nullptr,1,nullptr,0)!=pdPASS)
    Serial.println("FACE task failed");
}
}
