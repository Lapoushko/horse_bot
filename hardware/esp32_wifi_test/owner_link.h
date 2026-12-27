#pragma once
#include <psa/crypto.h>
#include <esp_random.h>
#include <lwip/sockets.h>
#include "toy_ota.h"
#include "ble_pairing.h"
void ownerAudioBlock(const uint8_t*,size_t);
bool otaControlFree();

// One TCP client. All fixed-size handshake fields are binary. No URLs or keys in logs.
class OwnerLink {
  enum Phase { Hello, Reveal, Proof, Button, Online };
  Phase phase=Hello;
  NetworkServer server{4211,1};
  NetworkClient client;
  alignas(16) uint8_t plain[528];
  uint8_t input[544], output[4096], transcript[163], candidate[32];
  size_t used=0, need=33, queued=0;
  psa_key_id_t ephemeral=0, rx=0, tx=0;
  uint32_t incoming=0, outgoing=0, since=0, last=0, colors=0;
  bool bad=false, enrolling=false;
  bool maintenance=false;
  static void wipe(void *ptr,size_t n) {
    volatile uint8_t *p=(volatile uint8_t*)ptr;
    while(n--) *p++=0;
  }
  static bool hash(const uint8_t *p,size_t n,uint8_t *out) {
    size_t written;
    return psa_hash_compute(PSA_ALG_SHA_256,p,n,out,32,&written)==PSA_SUCCESS && written==32;
  }
  static bool mac(const uint8_t *key,const uint8_t *data,size_t n,uint8_t *out) {
    psa_key_attributes_t a=PSA_KEY_ATTRIBUTES_INIT;
    const auto alg=PSA_ALG_HMAC(PSA_ALG_SHA_256);
    psa_set_key_type(&a,PSA_KEY_TYPE_HMAC);
    psa_set_key_algorithm(&a,alg);
    psa_set_key_usage_flags(&a,PSA_KEY_USAGE_SIGN_MESSAGE);
    psa_key_id_t k=0;
    if(psa_import_key(&a,key,32,&k)!=PSA_SUCCESS) return false;
    size_t len;
    bool ok=psa_mac_compute(k,alg,data,n,out,32,&len)==PSA_SUCCESS && len==32;
    psa_destroy_key(k);
    return ok;
  }
  static bool aes(const uint8_t *key,psa_key_id_t &id,bool encrypt) {
    psa_key_attributes_t a=PSA_KEY_ATTRIBUTES_INIT;
    psa_set_key_type(&a,PSA_KEY_TYPE_AES);
    psa_set_key_algorithm(&a,PSA_ALG_GCM);
    psa_set_key_usage_flags(&a,encrypt ? PSA_KEY_USAGE_ENCRYPT : PSA_KEY_USAGE_DECRYPT);
    return psa_import_key(&a,key,32,&id)==PSA_SUCCESS;
  }
  bool derive(const uint8_t *secret,size_t n) {
    uint8_t salt[32], prk[32], k[32];
    auto expand=[&](const char *info) {
      return mac(prk,(const uint8_t*)info,strlen(info),k);
    };
    bool ok=hash(transcript,n,salt) && mac(salt,secret,32,prk)
      && expand("toy2/c2d\1") && aes(k,rx,false)
      && expand("toy2/d2c\1") && aes(k,tx,true);
    if(ok && enrolling) {
      ok=expand("toy2/owner\1") && hash(k,32,candidate) && expand("toy2/sas\1");
      if(ok) colors=(uint32_t(k[0])<<16)|(k[1]<<8)|k[2];
    }
    wipe(prk,32); wipe(k,32);
    used=0; need=2; phase=Proof;
    return ok;
  }
  bool hello(BlePairing &pair) {
    memcpy(transcript,input,33);
    enrolling=input[0]=='P';
    used=0;
    if(!enrolling) {
      uint8_t secret[32];
      maintenance=input[0]=='U';
      if(maintenance) {
        if(!storageReady || storage.getBytes("otaKey",secret,32)!=32) return false;
      } else if(input[0]!='A'||!pair.copyDigest(secret)) return false;
      esp_fill_random(transcript+33,32);
      memcpy(output,transcript+33,32); queued=32;
      bool ok=derive(secret,65);
      wipe(secret,32); return ok;
    }
    if(!pair.unlinked()) return false;
    return generatePoint();
  }
  bool generatePoint() {
    psa_key_attributes_t a=PSA_KEY_ATTRIBUTES_INIT;
    psa_set_key_type(&a,PSA_KEY_TYPE_ECC_KEY_PAIR(PSA_ECC_FAMILY_SECP_R1));
    psa_set_key_bits(&a,256);
    psa_set_key_usage_flags(&a,PSA_KEY_USAGE_DERIVE);
    psa_set_key_algorithm(&a,PSA_ALG_ECDH);
    if(psa_generate_key(&a,&ephemeral)!=PSA_SUCCESS ||
       psa_export_public_key(ephemeral,output,65,&queued)!=PSA_SUCCESS || queued!=65) return false;
    memcpy(transcript+33,output,65);
    phase=Reveal; need=65;
    return true;
  }
  bool reveal() {
    uint8_t h[32],secret[32]; size_t len;
    if(input[0]!=4 || !hash(input,65,h) || memcmp(h,transcript+1,32)) return false;
    memcpy(transcript+98,input,65);
    bool ok=psa_raw_key_agreement(PSA_ALG_ECDH,ephemeral,input,65,secret,32,&len)==PSA_SUCCESS &&
            len==32 && derive(secret,163);
    wipe(secret,32);
    psa_destroy_key(ephemeral); ephemeral=0;
    return ok;
  }
  static void nonce(uint8_t *iv,uint32_t seq) {
    for(int i=0;i<4;i++) iv[11-i]=uint8_t(seq>>(8*i));
  }
  bool packet(BlePairing &pair,void (*dispatch)(const char*,unsigned long)) {
    if(phase==Hello) return hello(pair);
    if(phase==Reveal) return reveal();
    if(used==2) {
      need=2+(input[0]<<8)+input[1];
      return need>=19 && need<=529;
    }
    uint8_t iv[12]={}; size_t n;
    if(!++incoming) return false;
    nonce(iv,incoming);
    if(psa_aead_decrypt(rx,PSA_ALG_GCM,iv,12,input,2,input+2,used-2,plain,sizeof(plain),&n)!=PSA_SUCCESS
       || !n || n>511) return false;
    if(phase==Online && maintenance && plain[0]==0xb1) {
      used=0; need=2; last=millis();
      sendLine(toyOta.block(plain,n)); return true;
    }
    if(phase==Online && !maintenance && plain[0]==0xa1) {
      used=0; need=2; last=millis();
      ownerAudioBlock(plain,n);
      return true;
    }
    if(memchr(plain,0,n) || memchr(plain,'\n',n) || memchr(plain,'\r',n)) return false;
    used=0; need=2; plain[n]=0; last=millis();
    auto line=(const char*)plain;
    if(phase==Proof) {
      if(strcmp(line,"OPEN")) return false;
      if(enrolling) {
        if(!pair.unlinked()) return false;
        phase=Button; since=last; sendLine("PAIR COMPARE");
      } else {
        phase=Online; sendLine("AUTH OK");
      }
    } else if(phase==Online && maintenance) {
      sendLine(toyOta.command(line, otaControlFree() && !microphone.busy() && !runner.active() &&
        !voice.pending() && !waitingReply && !bleSerial.peerCount() && !microphone.dialog));
    } else if(phase==Online) dispatch(line,last);
    else return false;
    return true;
  }

 public:
  // Boot only, before listening. Independent Node crypto vectors in PROTOCOL_V2.md.
  // This never reads or enrolls an owner and cannot dispatch application commands.
  bool selfTest(BlePairing &pair) {
    static const uint8_t openFrame[]={0x00,0x14,0x97,0xa7,0x5b,0xbd,0x80,0xc0,0xa1,0x21,0xa7,0x01,0xb5,0x43,0x57,0x84,0x65,0xc8,0x24,0x22,0x3b,0x17};
    static const uint8_t expected[]={0x00,0x17,0x13,0x37,0x5b,0x48,0x6d,0xed,0x98,0xd4,0xe0,0x4b,0xf1,0x5d,0x21,0xb8,0x0e,0x21,0x53,0x85,0x7b,0xdf,0x77,0x99,0x4c};
    uint8_t key[32],digest[32];
    for(unsigned i=0;i<32;i++) key[i]=i;
    transcript[0]='A';
    for(unsigned i=0;i<64;i++) transcript[1+i]=i+32;
    enrolling=false;
    memcpy(input,openFrame,sizeof(openFrame));
    bool ok=hash(key,32,digest) && derive(digest,65);
    auto verify=[&](){
      used=sizeof(openFrame);
      return packet(pair,[](const char*,unsigned long){});
    };
    ok=ok && verify() && queued==sizeof(expected) && !memcmp(output,expected,queued) && !verify();
    closeLink();
    // P-256 generator point as the test peer, no permanent key or network I/O.
    static const uint8_t point[]={0x04,0x6b,0x17,0xd1,0xf2,0xe1,0x2c,0x42,0x47,0xf8,0xbc,0xe6,0xe5,0x63,0xa4,0x40,0xf2,0x77,0x03,0x7d,0x81,0x2d,0xeb,0x33,0xa0,0xf4,0xa1,0x39,0x45,0xd8,0x98,0xc2,0x96,0x4f,0xe3,0x42,0xe2,0xfe,0x1a,0x7f,0x9b,0x8e,0xe7,0xeb,0x4a,0x7c,0x0f,0x9e,0x16,0x2b,0xce,0x33,0x57,0x6b,0x31,0x5e,0xce,0xcb,0xb6,0x40,0x68,0x37,0xbf,0x51,0xf5};
    memcpy(input,point,65);
    enrolling=true;
    transcript[0]='P';
    ok=ok && hash(point,65,transcript+1) && generatePoint() && reveal();
    closeLink();
    enrolling=false;
    return ok;
  }
  bool engaged() { return client.fd()>=0; }
  bool online() const { return phase==Online && !bad; }
  IPAddress peerAddress() { return client.remoteIP(); }
  bool button() const { return phase==Button; }
  uint32_t ticket() const { return button() ? since : 0; }
  int color() const {
    uint32_t t=(millis()-since)%11000;
    if(t>=9000 || t%900>=650) return 0;
    return 1+((colors>>(22-2*(t/900)))&3);
  }
  void confirm(uint32_t pressed,BlePairing &pair) {
    if(!pressed || pressed!=ticket() || millis()-since<9000 || millis()-since>=44000) return;
    if(!pair.enrollDigest(candidate)) { bad=true; return; }
    phase=Online; last=millis(); sendLine("PAIR OK");
  }
  void sendLine(const char *line) {
    sendFrame(reinterpret_cast<const uint8_t*>(line),strlen(line));
  }
  size_t availableOutput() const { return sizeof(output)-queued; }
  void sendFrame(const uint8_t *line,size_t n) {
    if((!online() && !button()) || bad) return;
    size_t len;
    if(!n || n>600 || queued+n+18>sizeof(output) || !++outgoing) { bad=true; return; }
    auto p=output+queued;
    p[0]=(n+16)>>8; p[1]=uint8_t(n+16);
    uint8_t iv[12]={}; nonce(iv,outgoing);
    if(psa_aead_encrypt(tx,PSA_ALG_GCM,iv,12,p,2,(const uint8_t*)line,n,p+2,
                        sizeof(output)-queued-2,&len)!=PSA_SUCCESS) bad=true;
    else queued+=len+2;
  }
  void closeLink() {
    if(maintenance) toyOta.abortWrite();
    maintenance=false;
    client.stop();
    for(auto k:{rx,tx,ephemeral}) if(k) psa_destroy_key(k);
    rx=tx=ephemeral=0;
    wipe(candidate,32);
    phase=Hello; bad=false; incoming=outgoing=used=queued=0; need=33;
  }
  void poll(bool connected,BlePairing &pair,void (*dispatch)(const char*,unsigned long)) {
    if(!connected) { if(server) {closeLink(); server.end();} return; }
    if(!server) server.begin();
    if(!server) return;
    if(client.fd()<0) {
      client=server.accept(); since=last=millis();
      if(client.fd()>=0) {
        client.setNoDelay(true);
        int yes=1,idle=12,interval=4,count=3;
        int fd=client.fd();
        setsockopt(fd,SOL_SOCKET,SO_KEEPALIVE,&yes,sizeof(yes));
        setsockopt(fd,IPPROTO_TCP,TCP_KEEPIDLE,&idle,sizeof(idle));
        setsockopt(fd,IPPROTO_TCP,TCP_KEEPINTVL,&interval,sizeof(interval));
        setsockopt(fd,IPPROTO_TCP,TCP_KEEPCNT,&count,sizeof(count));
      }
      return;
    }
    if(bad || (button() && !pair.unlinked()) ||
       millis()-(online()?last:since)>=(online()?90000UL:button()?44000UL:8000UL)) return closeLink();
    if(queued) {
      int n=send(client.fd(),output,queued,MSG_DONTWAIT);
      if(n>0) { queued-=n; memmove(output,output+n,queued); }
      else if(!n || (errno!=EAGAIN && errno!=EWOULDBLOCK)) return closeLink();
      if(queued) return;
    }
    for(int j=0;j<16 && !queued;j++) {
      int n=recv(client.fd(),input+used,need-used,MSG_DONTWAIT);
      if(n<=0) {
        if(!n || (errno!=EAGAIN && errno!=EWOULDBLOCK)) closeLink();
        return;
      }
      used+=n;
      if(used==need && !packet(pair,dispatch)) return closeLink();
    }
  }
};
