#pragma once
#ifdef ARDUINO
#include <esp_wifi.h>
#endif

// Sole writer is loop(). Passwords never enter a response.
namespace ToyWifi {
constexpr unsigned limit=5;
struct Profiles { ToyNetwork items[limit]; };
static Profiles saved{};
static ToyNetwork pending{};
static unsigned count=0,current=0;
static uint32_t started=0,lastTry=0,interval=10000,epoch=0;
static bool joining=false,scanning=false,available=false;
static int found=-1;
static const char *result="idle";

static void wipe(void *ptr,size_t n){
  volatile uint8_t *p=(volatile uint8_t*)ptr;
  while(n--) *p++=0;
}
static int nibble(char c){
  if(c>='0' && c<='9') return c-'0';
  if(c>='a' && c<='f') return c-'a'+10;
  if(c>='A' && c<='F') return c-'A'+10;
  return -1;
}
static bool decode(const char *s,size_t n,char *out,size_t cap){
  if(!n || n%2 || n/2>=cap) return false;
  for(size_t i=0;i<n;i+=2){
    int a=nibble(s[i]),b=nibble(s[i+1]);
    if(a<0 || b<0 || !(a|b)) return false;
    out[i/2]=char(a*16+b);
  }
  out[n/2]=0;
  return true;
}
static bool parse(const char *s,ToyNetwork &p){
  const char *space=strchr(s,' ');
  if(!space || !decode(s,space-s,p.ssid,sizeof(p.ssid))) return false;
  const char *pass=space+1;
  if(!decode(pass,strlen(pass),p.password,sizeof(p.password))) return false;
  size_t n=strlen(p.password);
  if(n<8) return false;
  for(unsigned i=0;i<n;i++){
    unsigned char c=p.password[i];
    if(n==64 ? nibble(c)<0 : c<32 || c>126) return false;
  }
  return true;
}
static void hexName(const char *src,char *out){
  static const char digits[]="0123456789abcdef";
  for(int i=0;src[i] && i<32;i++){
    uint8_t c=src[i]; *out++=digits[c>>4]; *out++=digits[c&15];
  }
  *out=0;
}
static unsigned find(const char *name){
  for(unsigned i=0;i<count;i++) if(!strcmp(saved.items[i].ssid,name)) return i;
  return count;
}
static bool persist(const Profiles &next){
  if(!available) return false;
  if(!storage.isKey("wifi3") || memcmp(&saved,&next,sizeof(next)))
    if(storage.putBytes("wifi3",&next,sizeof(next))!=sizeof(next)) return false;
  saved=next;
  count=0;
  while(count<limit && saved.items[count].ssid[0]) ++count;
  // Retire the v2 copy only after the new list is durable.
  if(storage.isKey("staCfg")) storage.remove("staCfg");
  return true;
}
static void connectTo(const ToyNetwork *p,uint32_t now){
  WiFi.disconnect(false,true,300);
  wifiLost=true;
  lastTry=now;
  if(p) WiFi.begin(p->ssid,p->password);
}
static void begin(const ToyNetwork &legacy){
  available=storageReady;
  if(available && storage.isKey("wifi3")){
    if(storage.getBytesLength("wifi3")!=sizeof(saved) ||
       storage.getBytes("wifi3",&saved,sizeof(saved))!=sizeof(saved)){
      available=false; return;
    }
    for(auto &p:saved.items){
      p.ssid[32]=p.password[64]=0;
      if(!p.ssid[0]) break;
      ++count;
    }
  }else if(legacy.ssid[0]){
    saved.items[0]=legacy; count=1;
  }
  lastTry=millis();
  if(count) WiFi.begin(saved.items[0].ssid,saved.items[0].password);
}
static void rollback(const char *why,uint32_t now){
  joining=false; result=why;
  wipe(&pending,sizeof(pending));
  connectTo(count?&saved.items[current]:nullptr,now);
}
static void clearScan(){
  WiFi.scanDelete(); found=-1; scanning=false;
}
static void poll(uint32_t now,bool up,bool authorized,uint32_t link){
  const bool same=authorized && link==epoch;
  if(scanning){
    int n=WiFi.scanComplete();
    if(n!=WIFI_SCAN_RUNNING || now-started>=12000){
      scanning=false;
      found=n<0?-1:min(n,32);
      if(!same || n<0) clearScan();
    }
  }else if(found>=0 && (!same || now-started>=60000)) clearScan();
  if(joining){
    if(!same) return rollback("cancelled",now);
    if(now-started>=20000) return rollback("timeout",now);
    if(now-started<400 || !up || WiFi.SSID()!=pending.ssid) return;
    Profiles next{};
    next.items[0]=pending;
    unsigned j=1;
    for(unsigned i=0;i<count && j<limit;i++)
      if(strcmp(saved.items[i].ssid,pending.ssid)) next.items[j++]=saved.items[i];
    bool ok=persist(next);
    wipe(&next,sizeof(next));
    if(!ok) return rollback("storage",now);
    joining=false; current=0; result="saved";
    wipe(&pending,sizeof(pending));
  }
  if(up){ lastTry=now; interval=10000; }
  else if(!scanning && count && now-lastTry>=interval){
    current=(current+1)%count;
    connectTo(&saved.items[current],now);
    interval=min(uint32_t(60000),interval*2);
  }
}
static void command(const char *s,uint32_t now,bool busy){
  if(!pairing.allowMicrophone()) return sendToBle("NET ERR auth");
  char line[124],name[65];
  bool online=WiFi.status()==WL_CONNECTED && uint32_t(WiFi.localIP());
  if(!strcmp(s,"STATUS")){
    snprintf(line,sizeof(line),"NET STATUS %s count=%u active=%d result=%s ip=%s internet=%s",
      joining?"joining":scanning?"scanning":online?"online":"offline",count,
      online && !joining && count?int(current):-1,result,
      online?WiFi.localIP().toString().c_str():"0.0.0.0",InternetOTA::reachability());
    return sendToBle(line);
  }
  if(!strncmp(s,"SAVED ",6)){
    if(strlen(s)!=7 || s[6]<'0' || unsigned(s[6]-'0')>=count) return sendToBle("NET ERR index");
    hexName(saved.items[s[6]-'0'].ssid,name);
    snprintf(line,sizeof(line),"NET SAVED %c %s",s[6],name);
    return sendToBle(line);
  }
  if(!strcmp(s,"COUNT")){
    if(scanning) return sendToBle("NET SCANNING");
    if(found<0) return sendToBle("NET ERR scan");
    snprintf(line,sizeof(line),"NET COUNT %d",found);
    return sendToBle(line);
  }
  if(!strncmp(s,"AP ",3)){
    char *end=nullptr;
    unsigned long i=strtoul(s+3,&end,10);
    if(found<0 || nibble(s[3])<0 || s[3]>'9' || *end || i>=unsigned(found)) return sendToBle("NET ERR index");
    hexName(WiFi.SSID(i).c_str(),name);
    int auth=WiFi.encryptionType(i);
    const char *kind=auth==WIFI_AUTH_WPA2_PSK || auth==WIFI_AUTH_WPA_WPA2_PSK ||
       auth==WIFI_AUTH_WPA3_PSK || auth==WIFI_AUTH_WPA2_WPA3_PSK?"psk":"unsupported";
    snprintf(line,sizeof(line),"NET AP %lu %d %s %s",i,int(WiFi.RSSI(i)),kind,name[0]?name:"-");
    return sendToBle(line);
  }
  if(!strcmp(s,"CANCEL") && joining){
    rollback("cancelled",now); return sendToBle("NET CANCELLED");
  }
  if(busy || joining || scanning || InternetOTA::checking()) return sendToBle("NET ERR busy");
  if(!strcmp(s,"CHECK")){
    if(!online) return sendToBle("NET ERR offline");
    return sendToBle(InternetOTA::probe()?"NET CHECKING":"NET ERR unavailable");
  }
  if(!strcmp(s,"SCAN")){
    clearScan();
    if(WiFi.scanNetworks(true,false,false,180)!=WIFI_SCAN_RUNNING) return sendToBle("NET ERR scan");
    epoch=pairing.epoch(); started=now; scanning=true;
    return sendToBle("NET SCANNING");
  }
  if(!available) return sendToBle("NET ERR storage");
  if(!strncmp(s,"JOIN ",5)){
    if(!parse(s+5,pending)){
      wipe(&pending,sizeof(pending)); return sendToBle("NET ERR format");
    }
    if(count==limit && find(pending.ssid)==count){
      wipe(&pending,sizeof(pending)); return sendToBle("NET ERR full");
    }
  }else if(!strncmp(s,"USE ",4) || !strncmp(s,"FORGET ",7) || !strcmp(s,"RESET CONFIRM")){
    bool reset=!strcmp(s,"RESET CONFIRM"),use=s[0]=='U';
    unsigned i=0;
    if(!reset){
      const char *arg=s+(use?4:7);
      if(!decode(arg,strlen(arg),name,33)) return sendToBle("NET ERR format");
      i=find(name);
      if(i==count) return sendToBle("NET ERR unknown");
    }
    if(use) pending=saved.items[i];
    else{
      Profiles next{};
      if(!reset) for(unsigned j=0,k=0;j<count;j++) if(j!=i) next.items[k++]=saved.items[j];
      bool ok=persist(next);
      wipe(&next,sizeof(next));
      if(!ok) return sendToBle("NET ERR storage");
      if(reset || i==current){
        current=0; connectTo(count?&saved.items[0]:nullptr,now);
      }else if(i<current) --current;
      result="idle";
      return sendToBle(reset?"NET RESET OK":"NET FORGOT");
    }
  }else return sendToBle("NET ERR command");
  interval=10000; epoch=pairing.epoch(); started=now; joining=true; result="pending";
  connectTo(&pending,now);
  sendToBle("NET JOINING");
}
}
