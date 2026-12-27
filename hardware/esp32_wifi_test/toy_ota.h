#pragma once
#include <esp_ota_ops.h>
#include <psa/crypto.h>

class ToyOta {
  esp_ota_handle_t handle=0;
  const esp_partition_t *target=nullptr;
  uint32_t total=0, offset=0, touched=0;
  uint8_t expected[32];
  bool committed=false;
  static bool decode(const char *s,uint8_t *out) {
    if(strlen(s)!=64) return false;
    for(int i=0;i<64;i++) {
      char c=s[i];
      int n=c>='0'&&c<='9'?c-'0':c>='a'&&c<='f'?c-'a'+10:-1;
      if(n<0) return false;
      if(i%2) out[i/2]|=n; else out[i/2]=n<<4;
    }
    return true;
  }
 public:
  bool busy() const { return handle || committed; }
  void provision(const char *s) {
    uint8_t key[32]={};
    bool ok=decode(s,key) && storageReady && !storage.isKey("otaKey") &&
            storage.putBytes("otaKey",key,32)==32;
    memset(key,0,sizeof(key));
    Serial.println(ok?"OTA KEY OK":"OTA KEY REFUSED");
  }
  void abortWrite() {
    if(handle) esp_ota_abort(handle);
    handle=0;
  }
  void poll(bool online) {
    if(committed && millis()-touched>=900) ESP.restart();
    if(handle && (!online || millis()-touched>15000)) abortWrite();
  }
  const char *block(const uint8_t *p,size_t n) {
    if(!handle || n<=5 || ntohl(readOffset(p+1))!=offset || n-5>total-offset ||
       esp_ota_write(handle,p+5,n-5)!=ESP_OK) {
      abortWrite(); return "ERR write";
    }
    offset+=n-5;
    touched=millis();
    return "OK";
  }
  static uint32_t readOffset(const uint8_t *p) {
    uint32_t v; memcpy(&v,p,4); return v;
  }
  const char *command(const char *s,bool idle) {
    if(committed) return "ERR restarting";
    if(!strcmp(s,"STATUS")) return esp_ota_get_running_partition()->label;
    if(!strcmp(s,"ABORT")) { abortWrite(); return "ABORTED"; }
    if(!strncmp(s,"BEGIN ",6) && !handle) {
      if(!idle) return "ERR busy";
      target=esp_ota_get_next_update_partition(nullptr);
      char *end=nullptr;
      unsigned long len=strtoul(s+6,&end,10);
      if(!target || target==esp_ota_get_running_partition() || len<1024 ||
         len>target->size || *end!=' ' || !decode(end+1,expected)) return "ERR image";
      if(esp_ota_begin(target,OTA_WITH_SEQUENTIAL_WRITES,&handle)!=ESP_OK) {
        handle=0; return "ERR begin";
      }
      total=len; offset=0; touched=millis();
      return "READY";
    }
    if(!strcmp(s,"END") && handle && offset==total) {
      auto h=handle; handle=0;
      if(esp_ota_end(h)!=ESP_OK) return "ERR invalid";
      uint8_t digest[32],buf[1024]; size_t size=0;
      psa_hash_operation_t op=PSA_HASH_OPERATION_INIT;
      bool ok=psa_hash_setup(&op,PSA_ALG_SHA_256)==PSA_SUCCESS;
      for(size_t pos=0;ok && pos<total;pos+=sizeof(buf)) {
        size_t n=min(sizeof(buf),size_t(total-pos));
        ok=esp_partition_read(target,pos,buf,n)==ESP_OK &&
           psa_hash_update(&op,buf,n)==PSA_SUCCESS;
      }
      ok=ok && psa_hash_finish(&op,digest,32,&size)==PSA_SUCCESS && size==32 &&
         !memcmp(expected,digest,32);
      psa_hash_abort(&op);
      if(!ok || esp_ota_set_boot_partition(target)!=ESP_OK) return "ERR verify";
      touched=millis(); committed=true; return "REBOOT";
    }
    abortWrite(); return "ERR protocol";
  }
};
ToyOta toyOta;
