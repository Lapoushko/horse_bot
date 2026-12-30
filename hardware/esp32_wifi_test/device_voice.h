#pragma once
#include <atomic>
#include <esp_http_client.h>
#include <esp_crt_bundle.h>
#include <time.h>
#ifndef TOY_DEVICE_ORIGIN
#define TOY_DEVICE_ORIGIN ""
#endif

// Only a build-time HTTPS origin. A mobile client cannot redirect the microphone.
namespace DeviceVoice {
static constexpr char endpoint[]=TOY_DEVICE_ORIGIN "/v1/device/dialogue";
static bool available(){return !strncmp(endpoint,"https://",8) && endpoint[8] && endpoint[8]!='/';}
static bool enabled=false, mounted=false;
static constexpr char pref[]="deviceWake1";
struct Saved { uint8_t owner[32]; LocalWake::Templates refs; };
static bool save(){
  auto *p=new(std::nothrow) Saved{};
  if(!p)return false;
  p->refs=microphone.wake.model;
  bool ok=pairing.copyDigest(p->owner) && storage.putBytes(pref,p,sizeof(*p))==sizeof(*p);
  delete p;
  return ok;
}
static void restore(){
  if(!enabled || mounted)return;
  auto *p=new(std::nothrow) Saved{};
  uint8_t owner[32];
  bool ok=p && pairing.copyDigest(owner) && storage.getBytes(pref,p,sizeof(*p))==sizeof(*p)
    && !memcmp(owner,p->owner,32);
  if(ok)for(auto &w:p->refs)if(w.n<16 || w.n>125)ok=false;
  if(ok){
    microphone.wake.model=p->refs;
    microphone.wake.enabled=true;
    mounted=true;
  }else enabled=false;
  delete p;
}
static void suspend(){
  if(mounted)microphone.disableWake();
  mounted=false;
}
static void begin(){
  enabled=available() && storageReady && storage.getBytesLength(pref)==sizeof(Saved);
}
static std::atomic<bool> done{false},aborted{false};
static bool pending=false;
static uint8_t *body=nullptr,*answer=nullptr;
static size_t length=0,used=0;
static int status=0;
static char auth[65],nonce[33],stamp[24];
static uint32_t since=0;
static constexpr size_t limit=960044;
static esp_err_t receive(esp_http_client_event_t *e){
  if(aborted || millis()-since>55000)return ESP_FAIL;
  if(e->event_id==HTTP_EVENT_ON_DATA){
    if(e->data_len<0 || size_t(e->data_len)>limit-used)return ESP_FAIL;
    memcpy(answer+used,e->data,e->data_len);used+=e->data_len;
  }
  return ESP_OK;
}
static void worker(void*){
  esp_http_client_config_t cfg{};
  cfg.url=endpoint;cfg.crt_bundle_attach=esp_crt_bundle_attach;
  cfg.disable_auto_redirect=true;cfg.timeout_ms=30000;cfg.event_handler=receive;
  auto h=esp_http_client_init(&cfg);
  if(h){
    esp_http_client_set_method(h,HTTP_METHOD_POST);
    esp_http_client_set_post_field(h,(const char*)body,length);
    esp_http_client_set_header(h,"Content-Type","audio/wav");
    esp_http_client_set_header(h,"X-Toy-Id",CloudPair::deviceId);
    esp_http_client_set_header(h,"X-Toy-Time",stamp);
    esp_http_client_set_header(h,"X-Toy-Nonce",nonce);
    esp_http_client_set_header(h,"X-Toy-Mac",auth);
    if(!aborted && esp_http_client_perform(h)==ESP_OK && esp_http_client_is_complete_data_received(h))
      status=esp_http_client_get_status_code(h);
    esp_http_client_cleanup(h);
  }
  done=true;
  vTaskDelete(nullptr);
}
static void cleanup(){
  free(body);body=nullptr;free(answer);answer=nullptr;pending=false;
}
static bool submit(){
  size_t bytes=0;
  auto pcm=microphone.completedPcm(microphone.id(),bytes);
  if(pending || !pcm || !bytes || bytes>limit-44 || time(nullptr)<1700000000)return false;
  length=bytes+44;
  body=(uint8_t*)ps_malloc(length);answer=(uint8_t*)ps_malloc(limit);
  if(!body || !answer){cleanup();return false;}
  uint8_t header[44],sum[32],rnd[16];size_t written=0;
  ToyMicrophone::wavHeader(header,bytes);
  memcpy(body,header,44);memcpy(body+44,pcm,bytes);
  if(psa_hash_compute(PSA_ALG_SHA_256,body,length,sum,32,&written)!=PSA_SUCCESS || written!=32){
    cleanup();return false;
  }
  esp_fill_random(rnd,16);
  char digest[65],line[220];
  for(int i=0;i<16;i++)snprintf(nonce+2*i,3,"%02x",rnd[i]);
  for(int i=0;i<32;i++)snprintf(digest+2*i,3,"%02x",sum[i]);
  snprintf(stamp,sizeof(stamp),"%lld",(long long)time(nullptr));
  int n=snprintf(line,sizeof(line),"toy-dialog-v1:%s:%s:%s:%s",CloudPair::deviceId,stamp,nonce,digest);
  if(n<=0 || size_t(n)>=sizeof(line) || !cloudPair.dialogMac(line,n,auth)){cleanup();return false;}
  status=0;used=0;done=false;aborted=false;since=millis();pending=true;
  if(xTaskCreate(worker,"toy-dialog",10240,nullptr,1,nullptr)!=pdPASS){cleanup();return false;}
  return true;
}
static void poll(bool online){
  if(!pending)return;
  if(!online || !waitingReply || !enabled || millis()-since>55000)aborted=true;
  if(!done)return;
  waitingReply=false;
  Serial.printf("DEVICE response=%d cancelled=%u\n",status,unsigned(aborted.load()));
  if(!aborted && status==200 && used>=46 && !(used%2)){
    uint8_t h[44];ToyMicrophone::wavHeader(h,used-44);
    if(!memcmp(h,answer,44)){
      memmove(answer,answer+44,used-44);
      if(microphone.speak((int16_t*)answer,(used-44)/2))answer=nullptr;
    }
  }
  cleanup();
}
}
