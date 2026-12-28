#pragma once
#include <stdint.h>
#include <stdio.h>
#include <string.h>

// Steps last seconds, well below half the uint32_t clock range.
// A small backward tick is stale. A forward tick across wrap stays small.
inline uint32_t planElapsedMs(uint32_t now, uint32_t start) {
  const uint32_t delta = now - start;
  return delta < 0x80000000u ? delta : 0u;
}

// The authenticated controller resolves opaque IDs. No URLs, shell strings or credentials.
class SiteActions {
 public:
  static constexpr unsigned limit=32;
  using Sink=void(*)(const char*);
  using Random=uint32_t(*)();
  enum Outcome { Waiting, Success, Denied, Unavailable, Unknown, Timeout };

  bool allowed(unsigned slot) const {
    return slot && slot<=limit && entries[slot-1].device[0];
  }
  bool pending() const { return active!=0; }
  void clear(){ active=0; memset(entries,0,sizeof(entries)); }
  void cancel(Sink send){
    if(!active) return;
    if(outcome==Waiting) notify("CANCEL",send);
    active=0;
  }
  bool start(unsigned slot,uint32_t now,Sink send,Random random){
    if(active || !allowed(slot)) return false;
    active=slot;
    remote=entries[slot-1].route==Cloud;
    outcome=Waiting;
    started=now;
    snprintf(ticket,sizeof(ticket),"%08lx%08lx%08lx%08lx",
      (unsigned long)random(),(unsigned long)random(),(unsigned long)random(),(unsigned long)random());
    notify("OPEN",send);
    return true;
  }
  Outcome poll(uint32_t now,Sink send){
    if(!active) return Unknown;
    if(outcome==Waiting && expired(now)){
      notify("CANCEL",send);
      outcome=Timeout;
    }
    if(outcome!=Waiting) active=0;
    return outcome;
  }
  void command(const char *args,uint32_t now,bool busy,Sink send){
    if(!strncmp(args,"RESULT ",7)){
      const char *p=args+7;
      if(!active || outcome!=Waiting || expired(now) || strncmp(p,ticket,32) || p[32]!=' ')
        return send("SITE ERR stale");
      p+=33;
      const char *route=remote?"cloud ":"local ";
      if(strncmp(p,route,6)) return send("SITE ERR stale");
      p+=6;
      if(!strcmp(p,"OK")) outcome=Success;
      else if(!strcmp(p,"DENIED")) outcome=Denied;
      else if(!strcmp(p,"UNKNOWN")) outcome=Unknown;
      else if(!strcmp(p,"UNAVAILABLE")){
        // Only a definitive failure BEFORE dispatch may cross transports.
        if(!remote && entries[active-1].route==Hybrid){
          remote=true;
          started=now;
          return notify("OPEN",send);
        }
        outcome=Unavailable;
      }else return send("SITE ERR format");
      return send("SITE RESULT OK");
    }
    if(busy || active) return send("SITE ERR busy");
    if(!strcmp(args,"CLEAR")){clear();return send("SITE CLEAR OK");}
    if(strncmp(args,"SET ",4)) return send("SITE ERR command");
    const char *p=args+4;
    if(*p<'1'||*p>'9') return send("SITE ERR slot");
    unsigned slot=0;
    while(*p>='0' && *p<='9'){
      slot=slot*10+unsigned(*p++-'0');
      if(slot>limit) return send("SITE ERR slot");
    }
    if(*p++!=' ') return send("SITE ERR format");
    Entry entry{};
    if(!token(p,entry.device) || !token(p,entry.site)) return send("SITE ERR format");
    if(!strcmp(p,"local")) entry.route=Local;
    else if(!strcmp(p,"cloud")) entry.route=Cloud;
    else if(!strcmp(p,"hybrid")) entry.route=Hybrid;
    else return send("SITE ERR format");
    entries[slot-1]=entry;
    char line[24]; snprintf(line,sizeof(line),"SITE SET %u OK",slot);
    send(line);
  }
 private:
  enum Route:uint8_t { Local,Cloud,Hybrid };
  struct Entry {char device[25],site[25]; Route route;};
  Entry entries[limit]{};
  unsigned active=0;
  bool remote=false;
  Outcome outcome=Waiting;
  uint32_t started=0;
  char ticket[33]{};
  bool expired(uint32_t now) const {return planElapsedMs(now,started) >= (remote?20000u:8000u);}
  static bool token(const char *&p,char *out){
    unsigned n=0;
    while(*p && *p!=' '){
      char c=*p++;
      if(n>=24 || !((c>='a'&&c<='z') || (c>='A'&&c<='Z') ||
                    (c>='0'&&c<='9') || c=='_' || c=='-')) return false;
      out[n++]=c;
    }
    return n && *p++==' ';
  }
  void notify(const char *verb,Sink send) const {
    char line[120];
    auto &e=entries[active-1];
    snprintf(line,sizeof(line),"SITE %s %s %s %u %s %s",verb,ticket,
             remote?"cloud":"local",active,e.device,e.site);
    send(line);
  }
};
