#pragma once
#include "microphone.h"
#include <psa/crypto.h>

class Clips {
  struct Clip { uint8_t *bytes=nullptr; size_t length=0; };
  Clip clips[5], partial;
  uint8_t target=0;
  unsigned long touched=0;
  size_t offset=0;
  char digest[65]={};
  void ack(ToyMicrophone::Reply send) {
    char msg[40];
    snprintf(msg,sizeof(msg),"WAV ACK %u",unsigned(offset));
    send(msg);
  }
 public:
  bool uploading() const { return partial.bytes; }
  bool expired() const { return uploading() && millis()-touched>=12000; }
  bool has(unsigned slot) const { return slot<=4 && clips[slot].bytes; }
  void clear() {
    free(partial.bytes); partial={}; offset=0;
    for(auto &c:clips) { free(c.bytes); c={}; }
  }
  bool teach(LocalWake &wake) const {
    for(unsigned i=1;i<=3;i++)
      if(!has(i) || !wake.train(i-1,reinterpret_cast<const int16_t *>(clips[i].bytes),
                                 (clips[i].length-44)/2))return false;
    return wake.ready();
  }
  bool play(unsigned slot,ToyMicrophone &mic) {
    if(!has(slot)) return false;
    auto &c=clips[slot];
    if(!mic.speak(reinterpret_cast<int16_t *>(c.bytes),(c.length-44)/2)) return false;
    c={};
    return true;
  }
  // Body follows the validated turn ID. No execution before full SHA and header checks.
  bool command(const char *cmd,ToyMicrophone::Reply send) {
    unsigned slot,n; int end=0;
    if(!strncmp(cmd,"BEGIN ",6)) {
      char hex[65]={};
      if(sscanf(cmd,"BEGIN %1u %6u %64[0-9a-f]%n",&slot,&n,hex,&end)!=3 ||
         !end || cmd[end] || strlen(hex)!=64 || slot>4 || n<46 || n>960044 || n%2)
        return send("WAV ERR format"),false;
      if(uploading() || has(slot)) return send("WAV ERR busy"),false;
      partial.bytes=(uint8_t*)heap_caps_malloc(n,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
      if(!partial.bytes) return send("WAV ERR memory"),false;
      partial.length=n; target=slot; offset=0; touched=millis(); memcpy(digest,hex,65);
      ack(send); return false;
    }
    if(!uploading()) return send("WAV ERR inactive"),false;
    if(!strcmp(cmd,"OFFSET")) { ack(send); return false; }
    if(sscanf(cmd,"DATA %6u %n",&n,&end)==1 && end && cmd[end]) {
      if(n!=offset) { ack(send); return false; }
      const char *b64=cmd+end;
      const size_t len=strlen(b64);
      size_t count=0;
      if(len%4 || len>400 || mbedtls_base64_decode(partial.bytes+offset,partial.length-offset,
          &count,(const unsigned char*)b64,len)!=0 || !count || count>partial.length-offset)
        return send("WAV ERR data"),false;
      offset+=count; touched=millis(); ack(send); return false;
    }
    if(strcmp(cmd,"END")) return send("WAV ERR command"),false;
    if(offset!=partial.length) { ack(send); return false; }
    uint8_t expected[44],sum[32]; size_t written;
    ToyMicrophone::wavHeader(expected,offset-44);
    bool ok=!memcmp(expected,partial.bytes,44) &&
      psa_hash_compute(PSA_ALG_SHA_256,partial.bytes,offset,sum,32,&written)==PSA_SUCCESS && written==32;
    const char *digits="0123456789abcdef";
    for(unsigned i=0;ok && i<32;i++)
      ok=digest[2*i]==digits[sum[i]>>4] && digest[2*i+1]==digits[sum[i]&15];
    if(!ok) {
      free(partial.bytes); partial={}; offset=0;
      return send("WAV ERR integrity"),false;
    }
    memmove(partial.bytes,partial.bytes+44,offset-44);
    clips[target]=partial; partial={}; offset=0;
    char msg[32]; snprintf(msg,sizeof(msg),"WAV READY %u",unsigned(target)); send(msg);
    return target==0;
  }
};
