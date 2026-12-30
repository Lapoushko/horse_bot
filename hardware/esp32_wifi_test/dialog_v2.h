#pragma once
#include "clips.h"
#include "owner_link.h"
#include "udp_audio.h"
UdpAudio udpAudio;
MicUdp micUdp;

OwnerLink ownerLink;
Clips clips;
SiteActions siteActions;
using Sink = ToyMicrophone::Reply;
Sink control = nullptr;
uint32_t configActivity=0;
bool otaControlFree() { return !control; }
char turn[16]={};
unsigned long turnSince=0;
uint32_t queryNumber=0, wifiTicket=0;
bool executing=false;
bool streamEnabled=false;
PcmRing &pcmStream=microphone.ring;
void streamStats(const char*);
void streamStall();
void streamAck();


void sendOwner(const char *s) { ownerLink.sendLine(s); }
void emit(const char *s) { if(control) control(s); }

void resetTurn() {
  micUdp.stop();
  udpAudio.closeSession();
  pcmStream.clear();
  turn[0]=0;
  clips.clear();
  waitingReply=false;
  executing=false;
}
void cancelTurn(const char *reason="cancel") {
  streamStats(reason);
  bool notify = turn[0] || waitingReply || microphone.playing() || voice.pending();
  voice.cancel();
  wavDownload.revoke();
  runner.stop();
  microphone.stopPlayback();
  resetTurn();
  if(notify) emit("AUDIO STOPPED");
}
void dropControl() {
  streamStats("disconnect");
  streamEnabled=false;
  microphone.disableWake();
  control=nullptr;
  siteActions.clear();
  cancelTurn();
  microphone.abortRecord();
  microphone.dialog=bleDialog=false;
}
void planEvent(const char *line) {
  sendPlanMessage(emit,activePlanId,line);
  if(!strcmp(line,"PLAN DONE") || !strncmp(line,"ERR ",4)) resetTurn();
}
bool playSlot(uint8_t slot) {
  if(!clips.play(slot,microphone)) return false;
  emit("AUDIO PLAYING");
  return true;
}
void setupSpeech() {
  runner.sites=&siteActions;
  runner.siteSink=emit;
  runner.siteRandom=[]()->uint32_t{return esp_random();};
  runner.speak=playSlot;
  runner.speaking=[](){return microphone.speaking();};
  runner.silence=[](){microphone.stopPlayback();};
}
void setTurn(char type,unsigned long id) {
  snprintf(turn,sizeof(turn),"%c%lu",type,id);
  turnSince=millis();
  waitingReply=true;
  waitSince=turnSince;
  char msg[40];
  snprintf(msg,sizeof(msg),"TURN %s",turn);
  emit(msg);
}
void eventV2(const char *s) {
  if(!strcmp(s,"STREAM BUFFERING")) streamStall();
  if(!strcmp(s,"AUDIO DONE")) streamStats("done");
  if(!strcmp(s,"AUDIO ERR speaker_write")) streamStats("speaker_write");
  if(!strncmp(s,"MIC recording ",14)) {
    resetTurn();
    wavDownload.revoke();
    voice.cancel();
  }
  emit(s);
  if(!strncmp(s,"MIC ready ",10) || !strncmp(s,"MIC full ",9)) {
    if(microphone.dialog && microphone.hasSignal()) setTurn('M',microphone.id());
    else if(!microphone.hasSignal()) emit("MIC ERR no_signal");
  }
  if(!strcmp(s,"AUDIO DONE") && !runner.active()) {
    resetTurn();
    Serial.println("TRACE released");
  }
  if(!strcmp(s,"AUDIO ERR speaker_write")) cancelTurn();
}
void statusV2(const char *s) {
  char msg[124];
  snprintf(msg,sizeof(msg),"STATUS %s",s);
  emit(msg);
}
void runV2(const char *json,unsigned long now) {
  cJSON *root=cJSON_ParseWithOpts(json,nullptr,true);
  const auto *id=cJSON_GetObjectItemCaseSensitive(root,"id");
  const auto *ref=cJSON_GetObjectItemCaseSensitive(root,"turn");
  PlanRunner::Plan plan;
  const char *error=nullptr;
  if(!cJSON_IsObject(root) || !cJSON_IsNumber(id) || id->valueint<=0 || id->valuedouble!=id->valueint)
    error="ERR plan_id";
  else if(!turn[0] || !cJSON_IsString(ref) || strcmp(ref->valuestring,turn))
    error="ERR stale";
  else if(microphone.busy() || runner.active() || clips.uploading() || executing)
    error="ERR busy";
  else {
    error=PlanRunner::decode(cJSON_GetObjectItemCaseSensitive(root,"steps"),plan,
                              cJSON_GetObjectItemCaseSensitive(root,"clips"),
                              cJSON_GetObjectItemCaseSensitive(root,"sites"),
                              control==sendToUsb?nullptr:&siteActions);
    for(size_t i=0;!error && i<plan.count;i++)
      if(plan.clip[i] && !clips.has(plan.clip[i])) error="ERR unavailable";
  }
  if(error) sendPlanMessage(emit,cJSON_IsNumber(id)?id->valueint:0,error);
  else {
    activePlanId=id->valueint;
    executing=true; waitingReply=false; startOnRelease=false;
    runner.start(plan,now,planEvent);
  }
  cJSON_Delete(root);
}

void timedV2() {
  micUdp.tick();
  // A sender waiting for the group ACK may pause before block eight.
  // Publish the contiguous offset once, without extending the data deadline.
  if(pcmStream.data && pcmStream.group && pcmStream.received<pcmStream.total &&
     millis()-pcmStream.touched >= (udpAudio.active()?45UL:control==sendOwner?250UL:750UL) &&
     millis()-pcmStream.touched<12000) {
    Serial.printf("TRACE partial=%u group=%u\n",pcmStream.received,pcmStream.group);
    streamAck();
  }
  if(pcmStream.data && pcmStream.received<pcmStream.total && millis()-pcmStream.touched>=12000) {
    streamStats("timeout");
    microphone.stopPlayback();
    resetTurn();
    emit("AUDIO TIMEOUT");
  }
  if(control && !executing && turn[0] &&
     (clips.expired() || (!clips.uploading() && millis()-turnSince>=120000))) {
    resetTurn();
    emit("AUDIO TIMEOUT");
  }
}

void streamAck() {
  char line[80];
  // Build 21 validates the wire window independently of PSRAM capacity.
  snprintf(line,sizeof(line),"STREAM ACK %s %u %u",turn,pcmStream.received,min(65536u,pcmStream.credit()));
  pcmStream.group=0;
  emit(line);
}
struct StreamTiming {
  unsigned long begin=0, first=0, complete=0;
  unsigned stalls=0, blocks=0, initial=0;
  bool radio=false;
} timing;
void streamStall() {
  ++timing.stalls;
  Serial.printf("TRACE buffering rx=%u used=%u\n",pcmStream.received,pcmStream.consumed);
  pcmStream.threshold=min(pcmStream.allocated-480,max(32000u,pcmStream.threshold*2));
}
void streamStats(const char *result) {
  if(!pcmStream.data || !control) return;
  Serial.printf("BENCH %s %s mtu=%u bytes=%u blocks=%u start_ms=%lu rx_ms=%lu stalls=%u elapsed_ms=%lu\n",
    udpAudio.active()?"UDP":timing.radio?"BLE":control==sendOwner?"TCP":"USB",result,
    timing.radio?unsigned(pairing.mtu()):0u,pcmStream.received,timing.blocks,
    timing.first,timing.complete,timing.stalls,millis()-timing.begin);
}
void acceptAudio(const char *ref,unsigned offset,uint32_t crc,const uint8_t *bytes,unsigned n) {
  timedV2();
  if(!pcmStream.data || strcmp(ref,turn)) return emit("STREAM ERR stale");
  bool accepted=pcmStream.push(offset,bytes,n,crc);
  if(accepted) {
    ++timing.blocks;
    if(timing.blocks==1 || timing.blocks%128==0) {
      Serial.printf("TRACE rx=%u elapsed=%lu stack=%u heap=%u\n",pcmStream.received,
        millis()-timing.begin,unsigned(uxTaskGetStackHighWaterMark(nullptr)),ESP.getFreeHeap());
    }
    if(pcmStream.received==pcmStream.total) timing.complete=millis()-timing.begin;
  }
  if(!accepted || pcmStream.group>=(udpAudio.active()?4u:8u) ||
     pcmStream.credit()<(udpAudio.active()?1200u:480u) || pcmStream.received==pcmStream.total) streamAck();
  if(!microphone.playing() && pcmStream.received<pcmStream.total &&
     pcmStream.received>=32000 && pcmStream.allocated>=pcmStream.total) {
    // Reserve the predicted deficit for the remaining playback time.
    unsigned long elapsed=millis()-timing.begin;
    if(elapsed) {
      uint64_t sustainable=uint64_t(pcmStream.received)*700/elapsed;
      // Re-evaluate after a slow first burst instead of waiting for the
      // whole file even if throughput subsequently recovers.
      const unsigned deficit=sustainable>=32000 ? 0 :
        unsigned((32000-sustainable)*pcmStream.total/32000);
      pcmStream.threshold=min(pcmStream.total,max(timing.initial,deficit+16000u));
    }
  }
  if(!microphone.playing() && pcmStream.ready()) {
    Serial.printf("TRACE start=%u\n",pcmStream.received);
    if(!microphone.startStream()) { resetTurn(); return emit("AUDIO ERR speaker_init"); }
    timing.first=millis()-timing.begin;
    waitingReply=false;
    emit("AUDIO PLAYING");
  }
}
// A1 | Q/M | turn number | offset | crc32 | PCM. Integers little endian.
void ownerAudioBlock(const uint8_t *p,size_t n) {
  if(udpAudio.active() || control!=sendOwner || !streamEnabled || n<16 || n>494 || (p[1]!='Q' && p[1]!='M'))
    return sendOwner("STREAM ERR format");
  uint32_t fields[3];
  memcpy(fields,p+2,12);
  char ref[16];
  snprintf(ref,sizeof(ref),"%c%u",p[1],unsigned(fields[0]));
  acceptAudio(ref,fields[1],fields[2],p+14,n-14);
}
void streamCommand(const char *s) {
  if(!strcmp(s,"1")) { streamEnabled=true; return emit("STREAM 1 OK"); }
  if(!streamEnabled) return emit("STREAM ERR protocol");
  if(!turn[0] || strncmp(s,turn,strlen(turn)) || s[strlen(turn)]!=' ') return emit("STREAM ERR stale");
  s+=strlen(turn)+1;
  if(!strcmp(s,"CANCEL")) return cancelTurn("stream_cancel");
  unsigned n,pre,crc;
  int end=0;
  if(sscanf(s,"BEGIN %6u %5u%n",&n,&pre,&end)==2 && end && !s[end]) {
    if(executing || clips.uploading() || microphone.busy() || runner.active()) return emit("STREAM ERR busy");
    if(n<2 || n>960000 || n%2 || pre<3200 || pre>60000 || pre%2) return emit("STREAM ERR format");
    pcmStream.allocated=max(n,65536u);
    pcmStream.data=(uint8_t*)heap_caps_malloc(pcmStream.allocated,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
    if(!pcmStream.data) {
      pcmStream.allocated=65536;
      pcmStream.data=(uint8_t*)heap_caps_malloc(65536,MALLOC_CAP_SPIRAM|MALLOC_CAP_8BIT);
    }
    if(!pcmStream.data) return emit("STREAM ERR memory");
    pcmStream.total=n;
    pcmStream.threshold=max(pre,sendToBle==control?48000u:32000u);
    pcmStream.touched=millis();
    timing={};
    timing.begin=pcmStream.touched;
    timing.initial=pcmStream.threshold;
    timing.radio=control==sendToBle;
    Serial.printf("TRACE begin=%u allocated=%u\n",n,pcmStream.allocated);
    executing=true;
    return streamAck();
  }
  if(!pcmStream.data) return emit("STREAM ERR inactive");
  if(!strcmp(s,"OFFSET")) return streamAck();
  if(!strcmp(s,"UDP") && control!=sendToBle && !pcmStream.received && !udpAudio.active()) {
    if(WiFi.status()!=WL_CONNECTED || !udpAudio.openSession(emit)) emit("STREAM ERR udp");
    return;
  }
  if(udpAudio.active()) return emit("STREAM ERR transport");
  end=0;
  if(sscanf(s,"DATA %6u %8x %n",&n,&crc,&end)==2 && end && s[end]) {
    uint8_t bytes[300]; size_t len=0;
    if(!mbedtls_base64_decode(bytes,sizeof(bytes),&len,(const unsigned char*)s+end,strlen(s+end)))
      return acceptAudio(turn,n,crc,bytes,len);
  }
  emit("STREAM ERR format");
}

// MIC RAW uses byte offsets. One authenticated record per binary frame.
void sendRawMic(const char *args,Sink send) {
  if(send!=sendOwner && send!=sendToUsb) return send("MIC ERR transport");
  unsigned id,offset,count;
  int end=0;
  if(sscanf(args,"%10u %7u %1u%n",&id,&offset,&count,&end)!=3 || !end ||
     args[end] || !count || count>6 || !id || id!=microphone.id())
    return send("MIC ERR raw_request");
  size_t total=0;
  const uint8_t *pcm=microphone.completedPcm(id,total);
  if(!pcm) return send("MIC ERR no_completed_audio");
  if(offset%2 || offset>total) return send("MIC ERR offset");
  if(offset==total) return send("MIC EOF");
  count=min(count,unsigned((total-offset+575)/576));
  if(send==sendOwner && ownerLink.availableOutput()<count*610+128)
    return send("MIC ERR busy");
  uint8_t frame[592];
  for(unsigned i=0;i<count;i++) {
    unsigned n=min(576u,unsigned(total-offset));
    frame[0]=0xb1;
    frame[1]=count-i-1;
    frame[2]=uint8_t(n); frame[3]=uint8_t(n>>8);
    uint32_t fields[]={id,offset,uint32_t(total)};
    memcpy(frame+4,fields,sizeof(fields));
    memcpy(frame+16,pcm+offset,n);
    if(send==sendOwner) ownerLink.sendFrame(frame,16+n);
    else Serial.write(frame,16+n);
    offset+=n;
  }
}

bool dialogCommand(const char *s,unsigned long now,Sink send) {
  const bool radio=send==sendToBle;
  if(!strcmp(s,"CAPS")) {
    char msg[160];
    snprintf(msg,sizeof(msg),"CAPS 2 WIFI=1 WAV=1 SAY=1 TURN=1 MTU=%u CHUNK=300 STREAM=1 WIN=8 BIN=%u UDP=%u RAW=%u MUDP=%u VOL=1 NET=%u SITE=%u WAKE=1 DEVICE=%u",
             unsigned(radio?pairing.mtu():0),send==sendOwner?480u:0u,radio?0u:1u,radio?0u:1u,send==sendOwner?1u:0u,radio?1u:0u,send==sendToUsb?0u:1u,unsigned(DeviceVoice::available() && send!=sendToUsb));
    send(msg); return true;
  }
  if(!strcmp(s,"PROTO 2")) {
    if(control && control!=send) send("ERR controlled");
    else if(!control && (DeviceVoice::pending || microphone.busy() || runner.active() || voice.pending() || waitingReply))
      send("ERR busy");
    else {
      if(!control) {
        DeviceVoice::suspend();
        voice.cancel();
        wavDownload.revoke();
        bleDialog=false;
        microphone.dialog=false;
      }
      control=send;configActivity=millis();
      send("PROTO 2 OK");
    }
    return true;
  }
  if(!control) return false;
  if(send!=control) { send("ERR controlled"); return true; }
  timedV2();
  if(strcmp(s,"PING") && strcmp(s,"MIC STATUS") && strcmp(s,"AUDIO STATUS") &&
     strcmp(s,"DEVICE STATUS") && strcmp(s,"WAKE STATUS"))configActivity=millis();
  if(!strncmp(s,"DEVICE ",7)){
    if(send!=sendOwner && send!=sendToBle)send("DEVICE ERR transport");
    else if(!strcmp(s,"DEVICE STATUS"))send(DeviceVoice::enabled?"DEVICE ON":"DEVICE OFF");
    else if(!strcmp(s,"DEVICE OFF")){
      if(storageReady && (!storage.isKey(DeviceVoice::pref) || storage.remove(DeviceVoice::pref))){
        DeviceVoice::enabled=false;microphone.disableWake();send("DEVICE OFF OK");
      }else send("DEVICE ERR storage");
    }else if(strcmp(s,"DEVICE ON"))send("DEVICE ERR command");
    else if(!DeviceVoice::available())send("DEVICE ERR origin");
    else if(microphone.busy() || turn[0] || runner.active())send("DEVICE ERR busy");
    else if(!microphone.wake.enabled || !microphone.wake.ready())send("DEVICE ERR samples");
    else if(!storageReady || !DeviceVoice::save())send("DEVICE ERR storage");
    else {DeviceVoice::enabled=true;send("DEVICE ON OK");}
    return true;
  }
  if(!strncmp(s,"WAKE ",5)){
    if(send!=sendOwner && send!=sendToBle)send("WAKE ERR transport");
    else if(!strcmp(s,"WAKE OFF")){
      if(DeviceVoice::enabled && !storage.remove(DeviceVoice::pref))send("WAKE ERR storage");
      else {DeviceVoice::enabled=false;microphone.disableWake();send("WAKE OFF OK");}
    }else if(!strcmp(s,"WAKE STATUS")){
      send(microphone.wake.enabled?"WAKE ON":"WAKE OFF");
    }else if(!strncmp(s,"WAKE APPLY ",11)){
      if(turn[0]!='Q' || strcmp(s+11,turn))send("WAKE ERR stale");
      else if(!microphone.dialog || !microphone.armed())send("WAKE ERR dialog");
      else if(microphone.busy() || executing || runner.active() || clips.uploading() ||
              voice.pending() || pcmStream.data)send("WAKE ERR busy");
      else {
        microphone.disableWake();
        bool ok=clips.teach(microphone.wake);
        resetTurn();
        if(ok){microphone.wake.enabled=true;send("WAKE ON");}
        else {microphone.disableWake();send("WAKE ERR samples");}
      }
    }else send("WAKE ERR command");
    return true;
  }
  if(!strcmp(s,"PING")) send("PONG");
  else if(!strncmp(s,"SITE ",5)){
    if(send!=sendOwner && send!=sendToBle) send("SITE ERR transport");
    else siteActions.command(s+5,now,turn[0] || runner.active() || microphone.busy(),send);
  }
  else if(!strncmp(s,"STREAM ",7)) streamCommand(s+7);
  else if(!strcmp(s,"RELEASE")) { dropControl(); send("RELEASE OK"); }
  else if(!strcmp(s,"MIC STATUS")) microphone.command(s,statusV2);
  else if(!strncmp(s,"MIC UDP ",8) && send==sendOwner)
    micUdp.command(s+8,ownerLink.peerAddress(),microphone,send);
  else if(!strncmp(s,"MIC UDP ",8) && send==sendToUsb) {
    IPAddress dst;
    const char *args=strchr(s+8,' ');
    if(!args || args-s-8>15 || !dst.fromString(String(s+8).substring(0,args-s-8)) ||
       (uint32_t(dst)&uint32_t(WiFi.subnetMask()))!=(uint32_t(WiFi.localIP())&uint32_t(WiFi.subnetMask())))
      return send("MIC ERR address"),true;
    micUdp.command(args+1,dst,microphone,send);
  }
  else if(!strncmp(s,"MIC RAW ",8)) sendRawMic(s+8,send);
  else if(!strcmp(s,"MIC START")) {
    if(!microphone.active()) { cancelTurn(); microphone.command(s,eventV2); }
    else send("MIC ERR busy");
  } else if(!strcmp(s,"MIC STOP")) {
    if(microphone.active()) microphone.stop(eventV2);
    else send("MIC ERR inactive");
  } else if(!strcmp(s,"MIC CLEAR")) {
    cancelTurn(); microphone.abortRecord(); microphone.command(s,statusV2);
  } else if(!strcmp(s,"MIC ARM") || !strcmp(s,"MIC DISARM")) microphone.command(s,statusV2);
  else if(!strncmp(s,"MIC READ ",9) || !strcmp(s,"MIC LEVEL")) microphone.command(s,send,radio);
  else if(!strncmp(s,"MIC FILE ",9) && send!=sendOwner)
    wavDownload.command(s,now,WiFi.status()==WL_CONNECTED,WiFi.localIP(),radio,send);
  else if(!strcmp(s,"AUDIO STOP")) {
    bool notify=turn[0] || microphone.playing() || waitingReply;
    cancelTurn("audio_stop");
    if(!notify) send("AUDIO STOPPED");
  } else if(!strcmp(s,"AUDIO DIALOG") || !strcmp(s,"AUDIO LOCAL")) {
    if(microphone.busy() || runner.active()) send("AUDIO ERR busy");
    else {
      cancelTurn();
      if(!strcmp(s,"AUDIO LOCAL"))microphone.disableWake();
      microphone.dialog=!strcmp(s,"AUDIO DIALOG");
      if(microphone.dialog) microphone.command("MIC ARM",[](const char*){});
      send(microphone.dialog?"AUDIO DIALOG OK":"AUDIO LOCAL OK");
    }
  } else if(!strcmp(s,"AUDIO STATUS") || !strncmp(s,"AUDIO VOLUME ",13) || !strncmp(s,"AUDIO EQ",8))
    audioCommand(s,now,radio,send);
  else if(!strcmp(s,"REQUEST")) {
    if(microphone.active()) send("ERR busy");
    else {
      cancelTurn("new_request");
      if(!++queryNumber) ++queryNumber;
      setTurn('Q',queryNumber);
    }
  } else if(s[0]=='{') runV2(s,now);
  else if(!strncmp(s,"WAV ",4)) {
    const char *args=strchr(s+4,' ');
    if(!turn[0] || !args || size_t(args-s-4)!=strlen(turn) || memcmp(s+4,turn,strlen(turn)))
      send("WAV ERR stale");
    else if(!strcmp(args+1,"CANCEL")) cancelTurn();
    else if(executing || runner.active() || microphone.busy()) send("WAV ERR busy");
    else {
      bool active=clips.uploading();
      bool play=clips.command(args+1,send);
      if(active && !clips.uploading()) turnSince=millis();
      if(play) {
        executing=true; waitingReply=false;
        if(!playSlot(0)) { resetTurn(); send("AUDIO ERR speaker_init"); }
      }
    }
  } else send("ERR command");
  return true;
}
void ownerCommand(const char *s,unsigned long now) {
  if(!dialogCommand(s,now,sendOwner)) sendOwner("ERR protocol");
}
