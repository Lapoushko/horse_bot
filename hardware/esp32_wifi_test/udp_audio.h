#pragma once
#include <lwip/sockets.h>
#include <psa/crypto.h>
#include <esp_random.h>

class MicUdp {
  int fd=-1;
  sockaddr_in peer{};
  psa_key_id_t key=0;
  uint32_t record=0, seq=0, touched=0;
  uint8_t packet[1224];
 public:
  void stop() {
    if(fd>=0) ::close(fd);
    fd=-1;
    if(key) psa_destroy_key(key);
    key=0; record=seq=0;
  }
  void tick() {
    if(fd>=0 && (WiFi.status()!=WL_CONNECTED || millis()-touched>=12000)) stop();
  }
  void command(const char *args,IPAddress addr,ToyMicrophone &mic,void (*reply)(const char*)) {
    tick();
    if(!strcmp(args,"CLOSE")) { stop(); return reply("MIC UDP CLOSED"); }
    unsigned id,port,offset,count;
    int end=0;
    if(sscanf(args,"OPEN %10u %5u%n",&id,&port,&end)==2 && end && !args[end]) {
      size_t total=0;
      if(port<1024 || port>65535 || !id || !mic.completedPcm(id,total))
        return reply("MIC ERR raw_request");
      if(WiFi.status()!=WL_CONNECTED || !uint32_t(addr)) return reply("MIC ERR offline");
      stop();
      sockaddr_in local{};
      local.sin_family=AF_INET; local.sin_port=htons(4213);
      local.sin_addr.s_addr=WiFi.localIP();
      fd=socket(AF_INET,SOCK_DGRAM,IPPROTO_UDP);
      if(fd<0 || bind(fd,(sockaddr*)&local,sizeof(local))!=0) {
        stop(); return reply("MIC ERR udp");
      }
      peer.sin_family=AF_INET; peer.sin_port=htons(port); peer.sin_addr.s_addr=addr;
      uint8_t raw[32];
      esp_fill_random(raw,sizeof(raw));
      psa_key_attributes_t a=PSA_KEY_ATTRIBUTES_INIT;
      psa_set_key_type(&a,PSA_KEY_TYPE_AES);
      psa_set_key_algorithm(&a,PSA_ALG_GCM);
      psa_set_key_usage_flags(&a,PSA_KEY_USAGE_ENCRYPT);
      bool ok=psa_import_key(&a,raw,32,&key)==PSA_SUCCESS;
      if(ok) {
        record=id; touched=millis();
        char line[112];
        size_t pos=snprintf(line,sizeof(line),"MIC UDP READY %u %u 4213 ",id,unsigned(total));
        for(auto b:raw) { snprintf(line+pos,3,"%02x",b); pos+=2; }
        reply(line);
        explicit_bzero(line,sizeof(line));
      } else { stop(); reply("MIC ERR udp"); }
      explicit_bzero(raw,sizeof(raw));
      return;
    }
    end=0;
    if(sscanf(args,"GET %10u %7u %1u%n",&id,&offset,&count,&end)!=3 || !end ||
       args[end] || !count || count>4 || offset%1200) return reply("MIC ERR raw_request");
    size_t total=0;
    auto pcm=mic.completedPcm(id,total);
    if(fd<0 || record!=id || !pcm || offset>=total) return reply("MIC ERR inactive");
    touched=millis();
    unsigned sent=0;
    while(sent<count && offset<total) {
      if(!++seq) { stop(); return reply("MIC ERR udp"); }
      uint32_t h[]={htonl(seq),htonl(offset)};
      memcpy(packet,h,8);
      uint8_t iv[12]={};
      memcpy(iv+8,packet,4);
      unsigned n=min(1200u,unsigned(total-offset));
      size_t size=0;
      if(psa_aead_encrypt(key,PSA_ALG_GCM,iv,12,packet,8,pcm+offset,n,packet+8,
                          sizeof(packet)-8,&size)!=PSA_SUCCESS) {
        stop(); return reply("MIC ERR udp");
      }
      if(sendto(fd,packet,size+8,MSG_DONTWAIT,(sockaddr*)&peer,sizeof(peer))!=int(size+8)) break;
      offset+=n; ++sent;
    }
    char msg[64];
    snprintf(msg,sizeof(msg),"MIC UDP SENT %u %u %u",id,offset,sent);
    reply(msg);
  }
};

// Single-use receive key per TURN. Control and cumulative ACK stay on TCP/USB.
class UdpAudio {
  int fd=-1;
  psa_key_id_t key=0;
  uint8_t packet[1221], plaintext[1200];
 public:
  bool active() const { return fd>=0; }
  void closeSession() {
    if(fd>=0) ::close(fd);
    fd=-1;
    if(key) psa_destroy_key(key);
    key=0;
    memset(plaintext,0,sizeof(plaintext));
  }
  bool openSession(void (*reply)(const char*)) {
    fd=socket(AF_INET,SOCK_DGRAM,IPPROTO_UDP);
    sockaddr_in local{};
    local.sin_family=AF_INET;
    local.sin_port=htons(4212);
    local.sin_addr.s_addr=WiFi.localIP();
    if(fd<0 || bind(fd,(sockaddr*)&local,sizeof(local))!=0) {
      closeSession(); return false;
    }
    uint8_t raw[32];
    esp_fill_random(raw,sizeof(raw));
    psa_key_attributes_t a=PSA_KEY_ATTRIBUTES_INIT;
    psa_set_key_type(&a,PSA_KEY_TYPE_AES);
    psa_set_key_algorithm(&a,PSA_ALG_GCM);
    psa_set_key_usage_flags(&a,PSA_KEY_USAGE_DECRYPT);
    bool ok=psa_import_key(&a,raw,sizeof(raw),&key)==PSA_SUCCESS;
    if(ok) {
      char msg[96]="STREAM UDP 4212 ";
      size_t pos=strlen(msg);
      for(auto b:raw) { snprintf(msg+pos,3,"%02x",b); pos+=2; }
      reply(msg);
      explicit_bzero(msg,sizeof(msg));
    } else closeSession();
    explicit_bzero(raw,sizeof(raw));
    return ok;
  }
  void poll(PcmRing &ring,void (*accept)(const char*,unsigned,uint32_t,const uint8_t*,unsigned),const char *ref) {
    for(int i=0;i<6 && active() && ring.data && ring.received<ring.total;i++) {
      int n=recv(fd,packet,sizeof(packet),MSG_DONTWAIT);
      if(n<0) break;
      if(n<22 || n>1220 || n%2) continue;
      uint32_t off;
      memcpy(&off,packet,4);
      off=ntohl(off);
      if(off!=ring.received || unsigned(n-20)>ring.credit()) continue;
      uint8_t nonce[12]={};
      memcpy(nonce+8,packet,4);
      size_t len=0;
      if(psa_aead_decrypt(key,PSA_ALG_GCM,nonce,12,packet,4,packet+4,n-4,
                          plaintext,sizeof(plaintext),&len)!=PSA_SUCCESS) continue;
      accept(ref,off,esp_rom_crc32_le(0,plaintext,len),plaintext,len);
    }
  }
};
