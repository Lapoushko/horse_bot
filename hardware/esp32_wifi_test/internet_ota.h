#pragma once
#include "release_key.h"
#include <esp_http_client.h>
#include <esp_crt_bundle.h>
#include <time.h>
#define TOY_VERSION 6
#define TOY_STR1(x) #x
#define TOY_STR(x) TOY_STR1(x)

namespace InternetOTA {
constexpr char base[]="https://raw.githubusercontent.com/Lapoushko/horse_bot/dev/hardware/updates/";
constexpr char buildId[]="TOYS3R8:" TOY_STR(TOY_VERSION);
enum State { Idle, Checking, Current, Failed, Ready, Deferred };
static std::atomic<int> state{Idle};
static std::atomic<bool> cancel{false};
static uint8_t *image=nullptr;
static uint32_t version=0,length=0,attempted=0;
static uint8_t manifest[112];
static uint32_t nextCheck=0, quiet=0;
static bool synced=false;
static uint32_t number(const uint8_t *p){return ntohl(ToyOta::readOffset(p));}
static bool authentic(){
  psa_key_attributes_t a=PSA_KEY_ATTRIBUTES_INIT;
  psa_set_key_type(&a,PSA_KEY_TYPE_ECC_PUBLIC_KEY(PSA_ECC_FAMILY_SECP_R1));
  psa_set_key_bits(&a,256);
  psa_set_key_usage_flags(&a,PSA_KEY_USAGE_VERIFY_HASH);
  const auto alg=PSA_ALG_ECDSA(PSA_ALG_SHA_256);
  psa_set_key_algorithm(&a,alg);
  psa_key_id_t key=0;
  if(psa_import_key(&a,releasePublicKey,65,&key)!=PSA_SUCCESS) return false;
  uint8_t hash[32]; size_t n=0;
  bool ok=!memcmp(manifest,"TOYS3R8!",8) &&
    psa_hash_compute(PSA_ALG_SHA_256,manifest,48,hash,32,&n)==PSA_SUCCESS && n==32 &&
    psa_verify_hash(key,alg,hash,32,manifest+48,64)==PSA_SUCCESS;
  psa_destroy_key(key);
  return ok;
}
struct Sink { uint8_t *data; size_t size,used; uint32_t start; };
static esp_err_t event(esp_http_client_event_t *e){
  auto &s=*static_cast<Sink*>(e->user_data);
  if(cancel || millis()-s.start>90000) return ESP_FAIL;
  if(e->event_id==HTTP_EVENT_ON_DATA){
    if(esp_http_client_get_status_code(e->client)!=200 || size_t(e->data_len)>s.size-s.used) return ESP_FAIL;
    memcpy(s.data+s.used,e->data,e->data_len);
    s.used+=e->data_len;
  }
  return ESP_OK;
}
static bool fetch(const char *file,uint8_t *dst,size_t size){
  char url[160]; snprintf(url,sizeof(url),"%s%s",base,file);
  Sink sink{dst,size,0,millis()};
  esp_http_client_config_t cfg{};
  cfg.url=url; cfg.crt_bundle_attach=esp_crt_bundle_attach;
  cfg.timeout_ms=8000; cfg.disable_auto_redirect=true;
  cfg.event_handler=event; cfg.user_data=&sink;
  auto h=esp_http_client_init(&cfg);
  if(!h) return false;
  auto err=esp_http_client_perform(h);
  int code=esp_http_client_get_status_code(h);
  bool ok=!cancel && err==ESP_OK && code==200 && sink.used==size &&
    esp_http_client_is_complete_data_received(h);
  esp_http_client_cleanup(h);
  Serial.printf("AUTO HTTP %d bytes=%u ok=%d\n",code,unsigned(sink.used),int(ok));
  return ok;
}
// Report reachability of our HTTPS origin only. No third-party connectivity service.
static std::atomic<int> reach{0};
static std::atomic<bool> probing{false};
static std::atomic<uint32_t> generation{0};
static uint32_t probeGeneration=0;
static const char *reachability(){
  static const char *names[]={"unknown","checking","ok","failed"};
  return names[reach.load()];
}
static bool checking(){return probing || state!=Idle;}
static void probeTask(void*){
  uint8_t bytes[112];
  bool ok=fetch("stable.dat",bytes,sizeof(bytes));
  if(generation==probeGeneration) reach=ok?2:3;
  probing=false;
  vTaskDelete(nullptr);
}
static bool probe(){
  if(checking() || time(nullptr)<1735689600) return false;
  cancel=false;
  probeGeneration=generation.load();
  probing=true; reach=1;
  if(xTaskCreate(probeTask,"wifi-check",12288,nullptr,1,nullptr)==pdPASS) return true;
  probing=false; reach=0; return false;
}
static int download(){
  bool reachable=fetch("stable.dat",manifest,sizeof(manifest));
  if(!cancel) reach=reachable?2:3;
  if(!reachable || !authentic()) return Failed;
  version=number(manifest+8); length=number(manifest+12);
  if(version<=TOY_VERSION || version<=attempted) return Current;
  auto part=esp_ota_get_next_update_partition(nullptr);
  if(!part || length<1024 || length>part->size || length>0x300000 || cancel) return Failed;
  image=static_cast<uint8_t*>(ps_malloc(length));
  char name[32]; snprintf(name,sizeof(name),"toy-%u.bin",unsigned(version));
  if(!image || !fetch(name,image,length)) return Failed;
  uint8_t hash[32]; size_t n=0;
  if(psa_hash_compute(PSA_ALG_SHA_256,image,length,hash,32,&n)!=PSA_SUCCESS ||
    n!=32 || memcmp(hash,manifest+16,32)) return Failed;
  return Ready;
}
static void worker(void*){
  int result=download();
  state.store(cancel?Deferred:result);
  vTaskDelete(nullptr);
}
static void status(){
  Serial.printf("AUTO %s state=%d attempted=%u\n",buildId,int(state.load()),unsigned(attempted));
}
static void begin(){
  attempted=storage.getUInt("autoTry",0);
  status();
}
static void install(){
  char line[96];
  snprintf(line,sizeof(line),"BEGIN %u ",unsigned(length));
  size_t start=strlen(line);
  for(int i=0;i<32;i++) snprintf(line+start+2*i,3,"%02x",manifest[16+i]);
  if(strcmp(toyOta.command(line,true),"READY")) return;
  ToyFace::mode=ToyFace::Update;
  uint8_t frame[1029]={0xb1};
  for(uint32_t pos=0;pos<length;){
    uint32_t off=htonl(pos);
    size_t n=min(size_t(1024),size_t(length-pos));
    memcpy(frame+1,&off,4); memcpy(frame+5,image+pos,n);
    if(strcmp(toyOta.block(frame,n+5),"OK")) return;
    pos+=n;
    if(pos%16384==0) delay(1);
  }
  if(storage.putUInt("autoTry",version)!=4){toyOta.abortWrite();return;}
  const char *result=toyOta.command("END",true);
  Serial.printf("AUTO install %u %s\n",unsigned(version),result);
  if(strcmp(result,"REBOOT")) storage.putUInt("autoTry",attempted);
  else attempted=version;
}
static void poll(bool online,bool idle){
  uint32_t now=millis();
  if(online && !synced){
    configTime(0,0,"pool.ntp.org","time.cloudflare.com");
    synced=true;
  }
  if(!online || !idle) quiet=now;
  static uint32_t lastOffline=0;
  if(!online){
    lastOffline=now;
    if(reach!=0){ ++generation; reach=0; }
  }else if(now-lastOffline>45000 && time(nullptr)<1735689600 && reach==0) reach=3;

  if(probing){ if(!online) cancel=true; return; }
  int phase=state.load();
  if(phase==Checking){if(!online || !idle) cancel=true;return;}
  if(phase!=Idle){
    if(cancel || !online || !idle) phase=Deferred;
    if(phase==Current || phase==Ready) reach=2;
    if(phase==Ready) install();
    free(image); image=nullptr;
    Serial.printf("AUTO result=%d\n",phase);
    nextCheck=now+(phase==Current?21600000UL:phase==Deferred?60000UL:900000UL);
    state=Idle;
    return;
  }
  if(!online || !idle || now-quiet<30000 || int32_t(now-nextCheck)<0 ||
     time(nullptr)<1735689600 || !psramFound()) return;
  cancel=false; state=Checking;
  if(xTaskCreate(worker,"toy-https",12288,nullptr,1,nullptr)!=pdPASS) state=Failed;
}
}
