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
static constexpr uint16_t white=0xffff, pink=0xfaf2, gold=0xff46, dark=0x0846;
static constexpr uint16_t colors[]={0x56ff,0xfb2e,0x5ff6,0xff88,0xc45f,0x445f,0xa65f};

// A scan band lives in internal RAM, never in the PSRAM used by audio.
// Keep coordinates in screen space; clip every write to the current band.
class Band final : public Adafruit_GFX {
 public:
  static constexpr int rows=16;
  alignas(4) uint16_t pixels[240*rows];
  int top=0;
  Band():Adafruit_GFX(240,240){}
  void drawPixel(int16_t x,int16_t y,uint16_t c) override {
    if(unsigned(x)<240 && unsigned(y-top)<rows) pixels[(y-top)*240+x]=c;
  }
  void drawFastHLine(int16_t x,int16_t y,int16_t w,uint16_t c) override {
    if(unsigned(y-top)>=rows) return;
    int end=min(240,int(x)+w);
    for(int col=max(0,int(x));col<end;++col) pixels[(y-top)*240+col]=c;
  }
  void drawFastVLine(int16_t x,int16_t y,int16_t h,uint16_t c) override {
    if(unsigned(x)>=240) return;
    int end=min(top+rows,int(y)+h);
    for(int row=max(top,int(y));row<end;++row) pixels[(row-top)*240+x]=c;
  }
};
static Band canvas;

static void star(Band &g,int x,int y,int r,uint16_t c) {
  for(int j=-r;j<=r;j++){
    int w=(r-abs(j))*(r-abs(j))/(2*r);
    g.drawFastHLine(x-w,y+j,2*w+1,c);
  }
}
static void heart(Band &g,int x,int y,int r) {
  g.fillCircle(x-r,y-r,r,pink); g.fillCircle(x+r,y-r,r,pink);
  g.fillTriangle(x-2*r,y-r,x+2*r,y-r,x,y+2*r,pink);
  g.fillCircle(x-r-2,y-r-2,2,white);
}
static void draw(Band &g,int state,uint32_t ms,int energy) {
  const float t=ms*.001f;
  const uint16_t color=colors[state];
  const bool listen=state==Listen,talk=state==Talk,think=state==Think;
  const int mood=state==Idle ? (ms/3500)%6 : -1;
  const int shift=think ? 13*sinf(t*2) : listen ? 0 : 7*sinf(t*1.6f);
  const int x=120+shift,y=107+int(3*sinf(t*3))-(think?6:0);
  for(int row=g.top;row<g.top+Band::rows;row++)
    g.drawFastHLine(0,row,240,0x0804+((row*3/240)<<11)+row*6/240);
  g.drawCircle(120,120,112,0x31ad);
  for(int i=0;i<60;i++){
    float a=i*.10472f;
    int d=(i+60-int(ms/45%60))%60;
    if(state==Receive || state==Update) d%=20;
    if(d<9) g.fillCircle(120+112*cosf(a),120+112*sinf(a),1+d/3,color);
  }
  const int blink=min(110,abs(int(ms%3100)-2400));
  for(int side : {-1,1}){
    int cx=x+side*42,cy=y+(think?side*5:0);
    int open=(listen?32:27)*blink/110;
    if(mood==1 && side==1 && ms%3500<1200) open=0;
    if(mood==3 || state==Pair) heart(g,cx,cy,12);
    else if(mood==4 || open<4){
      for(int j=-17;j<=17;j++) g.fillCircle(cx+j,cy-5+j*j/33,4,color);
    }else{
      g.fillRoundRect(cx-21,cy-open,42,2*open,min(20,open),color);
      if(open>12){
        int px=cx+shift/3,py=cy-(think?7:0);
        g.fillCircle(px,py,min(13,open-4),dark);
        if(mood==2) star(g,px,py,12,gold);
        else {
          g.fillCircle(px-5,py-5,5,white);
          g.fillCircle(px+5,py+4,2,white);
        }
      }
    }
    g.fillRoundRect(cx+side*16-11,y+37,22,8,4,pink);
    if(listen || think){
      int b=cy-41-(listen?energy/18:0);
      for(int j=-13;j<=13;j++) g.fillCircle(cx+j,b+j*j/45+side*j/4,2,color);
    }
    if(listen){
      for(int j=0;j<3;j++){
        int h=6+(energy*(3-j))/24;
        g.fillRoundRect(118+side*(80+j*8),110-h,5,h*2,2,j?color:white);
      }
    }else if(!think){
      star(g,120+side*67,62+side*7,6+int(3*sinf(4*t+side)),gold);
    }
  }
  int my=y+55;
  if(talk && energy>5){
    int h=5+energy/10,w=14+energy/16;
    g.fillRoundRect(x-w,my-h,2*w,2*h,min(w,h),pink);
    g.fillRoundRect(x-w+3,my-h+3,2*w-6,2*h-6,min(w,h)-3,dark);
    if(h>10) g.fillRoundRect(x-10,my+h-10,20,7,3,0xfc39);
  }else if(think || mood==5){
    g.fillCircle(x+9,my,9,color); g.fillCircle(x+9,my,5,dark);
  }else{
    for(int j=-22;j<=22;j++) g.fillCircle(x+j,my+5-j*j/48,3,white);
  }
  if(think || state==Receive || state==Update){
    for(int i=-1;i<=1;i++){
      float pulse=(1+sinf(t*6-i*1.4f))*.5f;
      g.fillCircle(120+22*i,39-int(7*pulse),4+int(3*pulse),color);
    }
  }else if(listen || talk){
    for(int i=-6;i<=6;i++){
      int h=2+int(energy*(1+sinf(i*1.3f+t*12))/35);
      g.fillRoundRect(118+i*8,198-h,5,2*h,2,color);
    }
  }else if(mood==1 || state==Pair) heart(g,120,47,6);
  lcd.drawRGBBitmap(0,g.top,g.pixels,240,Band::rows);
}
static void task(void*) {
  SPI.begin(12,-1,11,10);
  lcd.begin(20000000);
  Serial.println("FACE ready");
  int prev=-1,energy=0;
  uint32_t since=0,demo=0;
  for(;;){
    uint32_t now=millis();
    int s=mode.load(),v=meter.exchange(0);
    if(preview.exchange(false)) demo=now;
    if(s!=Idle || now-demo>=15000) demo=0;
    if(demo){
      const int sequence[]={Listen,Think,Receive,Talk,Pair};
      s=sequence[(now-demo)/3000];
      v=int(105+100*sinf(now*.015f));
    }
    if(prev!=s){prev=s;since=now;energy=0;Serial.printf("FACE %d\n",s);}
    energy=max(v,energy*2/3);
    for(canvas.top=0;canvas.top<240;canvas.top+=Band::rows){
      draw(canvas,s,now-since,energy);
      if(canvas.top%48==32) vTaskDelay(1);
    }
    vTaskDelay(pdMS_TO_TICKS(s==Idle ? 42 : 16));
  }
}
static void begin(){
  if(xTaskCreatePinnedToCore(task,"toy-face",5120,nullptr,1,nullptr,0)!=pdPASS)
    Serial.println("FACE task failed");
}
}
