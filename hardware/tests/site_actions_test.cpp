// Host-only test: same PlanRunner and SiteActions, no BLE, GPIO or browser.
#include <cassert>
#include <string>
#include <vector>
#include "../esp32_wifi_test/plan_runner.h"
using namespace std;
static vector<string> events;
static SiteActions sites;
static bool voice=false;
static void capture(const char *s){events.emplace_back(s);}
static uint32_t randomWord(){static uint32_t i=0;return ++i;}
static void cmd(string s,uint32_t now=0,bool busy=false){
  sites.command(s.c_str(),now,busy,capture);
}
static string ticket(){
  for(auto it=events.rbegin();it!=events.rend();++it)
    if(it->find("SITE OPEN ")==0)return it->substr(10,32);
  abort();
}
static unsigned opens(){
  unsigned n=0;
  for(auto &s:events) if(s.find("SITE OPEN ")==0) n++;
  return n;
}
int main(){
  PlanRunner r(48);
  r.sites=&sites; r.siteSink=capture; r.siteRandom=randomWord;
  r.speak=[](uint8_t){voice=true;return true;};
  r.speaking=[](){return voice;}; r.silence=[](){voice=false;};
  cmd("SET 0 laptop news hybrid"); assert(events.back()=="SITE ERR slot");
  cmd("SET 33 laptop news hybrid"); assert(events.back()=="SITE ERR slot");
  cmd("SET 1 laptop https://example.org hybrid"); assert(events.back()=="SITE ERR format");
  cmd("SET 1 laptop news hybrid"); assert(sites.allowed(1));
  cmd("SET 2 tablet story local"); assert(sites.allowed(2));
  cmd("SET 32 laptop music cloud"); assert(sites.allowed(32));
  cJSON site{"open_site"},blink{"blink"},say{"say"},dance{"dance"};
  cJSON first{&site},second{&dance},steps{&first},one{1},refs{&one},clip{1},clips{&clip};
  first.next=&second;site.next=&blink;blink.next=&say;
  PlanRunner::Plan p;
  assert(PlanRunner::decode(&steps,p,&clips)!=nullptr); // legacy path
  one.valueint=one.valuedouble=3;
  assert(PlanRunner::decode(&steps,p,&clips,&refs,&sites)!=nullptr);
  assert(!opens());
  one.valueint=one.valuedouble=1;
  assert(!PlanRunner::decode(&steps,p,&clips,&refs,&sites));
  // Simulate both loop orders with the real runner and SITE RESULT handler.
  for(uint32_t start : {1001u, 0xfffffff0u}){
    for(unsigned slot : {2u,32u}){
      p.slot[0]=slot;
      const uint32_t limit=slot==2 ? 8000u : 20000u;
      // Wi-Fi dispatch inside poll: cached loop tick is older (1000 vs 1001).
      r.start(p,start,capture);
      r.update(start-1u);
      assert(r.active() && r.blinking() && voice);
      r.update(start+limit-1u);
      assert(r.active() && !r.blinking());
      r.update(start+limit);
      assert(!r.active() && events.back()=="ERR site_timeout");

      // BLE dispatch after update: accept a result on the last valid tick.
      r.update(start-1u);
      r.start(p,start,capture);
      r.update(start+1u);
      cmd("RESULT "+ticket()+(slot==2?" local OK":" cloud OK"),start+limit-1u,true);
      voice=false;
      r.update(start+limit);
      assert(events.back()=="START step=2 action=dance");
      r.stop();
    }
    p.slot[0]=1;
    r.start(p,start-1u,capture);
    cmd("RESULT "+ticket()+" local UNAVAILABLE",start,true);
    r.update(start-1u);
    r.update(start+19999u);
    assert(r.active());
    r.update(start+20000u);
    assert(!r.active() && events.back()=="ERR site_timeout");
  }
  events.clear();
  r.start(p,0,capture);
  assert(voice && r.blinking() && opens()==1);
  string id=ticket();
  cmd("CLEAR",1,true); assert(events.back()=="SITE ERR busy");
  cmd("RESULT "+id+" local UNAVAILABLE",50,true);
  assert(events.back()=="SITE OPEN "+id+" cloud 1 laptop news");
  cmd("RESULT "+id+" local OK",60,true); assert(events.back()=="SITE ERR stale");
  cmd("RESULT "+id+" cloud OK",70,true);
  cmd("RESULT "+id+" cloud OK",80,true); assert(events.back()=="SITE ERR stale");
  r.update(1200); assert(r.active() && voice && !r.blinking());
  voice=false;r.update(1300);assert(events.back()=="START step=2 action=dance");
  r.update(4300);assert(events.back()=="PLAN DONE" && opens()==2);
  r.start(p,5000,capture);
  r.update(13000);assert(!voice && events.back()=="ERR site_timeout" && opens()==3);
  r.start(p,14000,capture);
  id=ticket();r.stop();
  cmd("RESULT "+id+" local OK",14050);
  assert(events.back()=="SITE ERR stale" && opens()==4);
  for(auto verdict:{"DENIED","UNKNOWN"}){
    r.start(p,15000,capture);
    cmd("RESULT "+ticket()+" local "+verdict,15010,true);
    r.update(15015);
    assert(!r.active() && !voice);
  }
  assert(opens()==6);
  p.slot[0]=2;r.start(p,18000,capture);
  cmd("RESULT "+ticket()+" local UNAVAILABLE",18001,true);
  r.update(18002);assert(events.back()=="ERR site_unavailable" && opens()==7);
  p.slot[0]=32;r.start(p,0xfffffff0u,capture);
  cmd("RESULT "+ticket()+" local OK",5,true);assert(events.back()=="SITE ERR stale");
  r.update(20000);assert(events.back()=="ERR site_timeout");
  sites.clear();r.start(p,0,capture);
  assert(!r.active() && opens()==8);
  cmd("SET 1 desk book local");cmd("SET 2 phone album hybrid");
  site.next=nullptr;
  cJSON again{"open_site"},two{2};
  one.next=&two;second.child=&again;
  assert(!PlanRunner::decode(&steps,p,nullptr,&refs,&sites));
  r.start(p,1,capture);
  string firstId=ticket();
  cmd("RESULT "+firstId+" local OK",2,true);
  r.update(3);
  assert(opens()==10 && ticket()!=firstId && r.active());
  cmd("RESULT "+firstId+" local OK",4,true);
  assert(events.back()=="SITE ERR stale");
  cmd("RESULT "+ticket()+" local OK",5,true);
  r.update(6);
  assert(!r.active() && events.back()=="PLAN DONE");
  // A missing second resource must block the first action too.
  two.valuedouble=two.valueint=3;
  assert(PlanRunner::decode(&steps,p,nullptr,&refs,&sites));
  assert(opens()==10);
  // No change for a blink-only plan.
  first.child=&blink;blink.next=nullptr;first.next=nullptr;
  assert(!PlanRunner::decode(&steps,p));
  r.start(p,0,capture);r.update(1000);
  assert(!r.active() && events.back()=="PLAN DONE" && opens()==10);
  puts("Site dispatch and step barrier tests passed");
}
