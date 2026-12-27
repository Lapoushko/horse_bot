// Host tests use the actual BLE command parser, profile store and retry state machine.
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
using std::min;
struct ToyNetwork {char ssid[33]; char password[65];};
static unsigned millis(){return 0;}
static bool storageReady=true,wifiLost=false;
struct FakeStorage {
  bool fail=false,legacy=true;
  std::string blob;
  bool isKey(const char* key){return !strcmp(key,"wifi3")?!blob.empty():legacy;}
  bool remove(const char*){return !(legacy=false);}
  size_t getBytesLength(const char*){return blob.size();}
  size_t getBytes(const char*,void* p,size_t n){memcpy(p,blob.data(),n);return n;}
  size_t putBytes(const char*,const void* p,size_t n){
    if(fail)return 0;
    blob.assign(static_cast<const char*>(p),n);
    return n;
  }
} storage;
struct Peer {
  bool authorized=false;
  bool allowMicrophone(){return authorized;}
  unsigned epoch(){return 7;}
} pairing;
static std::string reply;
void sendToBle(const char* s){reply=s;assert(reply.size()<127);}
namespace InternetOTA {
 bool checking(){return false;}
 bool probe(){return true;}
 const char* reachability(){return "unknown";}
}
enum {WL_CONNECTED=3,WIFI_SCAN_RUNNING=-1,WIFI_AUTH_WPA2_PSK=3,WIFI_AUTH_WPA_WPA2_PSK,
      WIFI_AUTH_WPA3_PSK,WIFI_AUTH_WPA2_WPA3_PSK};
struct IP {
 operator uint32_t()const{return 1;}
 std::string toString()const{return "192.0.2.1";}
};
struct Radio {
  std::string name;
  bool up=false;
  int status(){return up?WL_CONNECTED:0;}
  IP localIP(){return {};}
  std::string SSID(){return name;}
  std::string SSID(unsigned){return "A B";}
  int RSSI(unsigned){return -50;}
  int encryptionType(unsigned){return WIFI_AUTH_WPA2_PSK;}
  void disconnect(bool,bool,int){name.clear();up=false;}
  void begin(const char *n,const char*){name=n;}
  void scanDelete(){}
  int scanNetworks(bool,bool,bool,int){return WIFI_SCAN_RUNNING;}
  int scanComplete(){return 1;}
} WiFi;
#include "../esp32_wifi_test/wifi_setup.h"
static unsigned now=100;
static void check(std::string s,std::string expected,bool busy=false){
  reply.clear();
  ToyWifi::command(s.c_str(),now,busy);
  if(reply!=expected){fprintf(stderr,"Unexpected response: %s\n",reply.c_str());abort();}
}
static void tick(unsigned dt,bool up=true,unsigned link=7){
  now+=dt;
  WiFi.up=up;
  ToyWifi::poll(now,up,pairing.authorized,link);
}
int main(){
  using namespace ToyWifi;
  begin({"old","sample-pass"});
  assert(count==1 && WiFi.name=="old");
  check("STATUS","NET ERR auth");
  check("RESET CONFIRM","NET ERR auth");
  pairing.authorized=true;
  const std::string pass=" 3132333435363738";
  check("JOIN 41"+pass,"NET ERR busy",true);
  check("JOIN 00"+pass,"NET ERR format");
  check("JOIN 41 61","NET ERR format");
  check("JOIN 41"+pass+"00","NET ERR format");
  check("JOIN 41"+pass,"NET JOINING");
  tick(20001,false);
  assert(WiFi.name=="old" && count==1 && storage.blob.empty());
  check("JOIN 41"+pass,"NET JOINING");
  tick(500,true,8);
  assert(WiFi.name=="old" && !joining && !pending.password[0]);
  check("SCAN","NET SCANNING");
  check("COUNT","NET SCANNING");
  tick(1000);
  check("COUNT","NET COUNT 1");
  check("AP 0","NET AP 0 -50 psk 412042");
  check("AP 1","NET ERR index");
  check("JOIN 41"+pass,"NET JOINING");
  storage.fail=true;
  tick(500);
  assert(WiFi.name=="old" && count==1);
  storage.fail=false;
  for(int i=1;i<=4;i++){
    check("JOIN 4"+std::to_string(i)+pass,"NET JOINING");
    tick(500);
  }
  assert(count==5 && !storage.legacy);
  check("SAVED 0","NET SAVED 0 44");
  check("STATUS","NET STATUS online count=5 active=0 result=saved ip=192.0.2.1 internet=unknown");
  check("CHECK","NET CHECKING");
  check("JOIN 44 4141414141414141","NET JOINING");
  tick(500);
  assert(count==5 && !strcmp(saved.items[0].password,"AAAAAAAA"));
  saved={}; count=0;
  begin({});
  assert(count==5 && WiFi.name=="D");
  check("JOIN 44 4141414141414142","NET JOINING");
  tick(20001,false);
  assert(!strcmp(saved.items[0].password,"AAAAAAAA"));
  check("JOIN 45"+pass,"NET ERR full");
  check("USE 41","NET JOINING");
  check("CANCEL","NET CANCELLED");
  assert(WiFi.name=="D");
  check("USE 41","NET JOINING");
  tick(500);
  assert(count==5 && WiFi.name=="A");
  tick(11000,false);
  assert(WiFi.name=="D");
  check("FORGET 41","NET FORGOT");
  assert(count==4 && current==0);
  check("RESET","NET ERR command");
  check("RESET CONFIRM","NET RESET OK");
  assert(count==0 && WiFi.name.empty());
  begin({"old","sample-pass"});
  assert(count==0 && WiFi.name.empty());
  puts("Wi-Fi profile tests passed");
}
