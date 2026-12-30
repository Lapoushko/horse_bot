#include "../esp32_wifi_test/local_wake.h"
#include <cassert>
#include <cstdio>
#include <fstream>
#include <vector>
#include <string>
int main(int argc,char**){
  LocalWake w;
  assert(!w.ready() && !w.enabled && !w.train(0,nullptr,0));
  for(int i=1;i<=128000;i++)
    assert(w.command(0)==(i==128000?LocalWake::Empty:LocalWake::Continue));
  w.beginCommand();
  for(int i=0;i<3328;i++)assert(w.command(i%2?100:-100)==LocalWake::Continue);
  for(int i=1;i<=8192;i++)assert(w.command(0)==(i==8192?LocalWake::Complete:LocalWake::Continue));
  w.beginCommand();
  for(int i=1;i<=480000;i++)assert(w.command(i%2?100:-100)==(i==480000?LocalWake::Complete:LocalWake::Continue));
  puts("Endpoint tests passed");
  if(argc==1)return 0;
  for(int i=0;i<15;i++){
    std::ifstream f("wake"+std::to_string(i)+".wav",std::ios::binary);
    assert(f);f.seekg(44);
    std::vector<int16_t> pcm;
    int16_t v;
    while(f.read((char*)&v,2))pcm.push_back(v);
    if(i<3 && pcm.size()>32000)pcm.resize(32000);
    if(i<3)assert(w.train(i,pcm.data(),unsigned(pcm.size())));
    if(i<2)continue;
    w.reset();
    bool hit=false;
    for(int j=0;j<4096;j++)w.listen(0);
    for(auto x:pcm)hit|=w.listen(x/12);
    for(int j=0;j<4096;j++)hit|=w.listen(0);
    assert(hit==(i<=4));
    printf("%d %.3f %d\n",i,w.score,hit);
  }
  w.clear();assert(!w.ready());
}
