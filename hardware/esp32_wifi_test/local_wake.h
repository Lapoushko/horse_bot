#pragma once
#include <stdint.h>
#include <array>
#include <math.h>
#include <string.h>

// Local template matcher. 16 ms frames, no network or dynamic allocation.
class LocalWake {
  enum { N=256, Bands=12, Max=125 };
  struct Feature { int8_t band[Bands]; };
  struct Word { Feature f[Max]; unsigned n; };
 public:
  using Templates=std::array<Word,3>;
  Templates model{};
 private:
  Word heard{};
  int16_t block[N]{};
  unsigned pos=0, quiet=0, warm=0, ticks=0, voiced=0;
  float noise=3, window[N]{}, coeff[Bands*4]{}, row[Max+1]{};
  bool overflow=false;
  static float level(const int16_t *x) {
    float power=0;
    for(int i=1;i<N;i++){float d=float(x[i])-x[i-1];power+=d*d;}
    return sqrtf(power/N);
  }
  void features(const int16_t *x,Feature &out) {
    float v[Bands], mean=0, sum=1;
    for(int k=0;k<Bands;k++){
      float energy=0;
      for(int j=0;j<4;j++){
        float a=coeff[k*4+j], b=0,c=0;
        for(int i=1;i<N;i++){
          float y=(x[i]-x[i-1])*window[i]+a*b-c;
          c=b;b=y;
        }
        energy+=b*b+c*c-a*b*c;
      }
      v[k]=logf(1+fabsf(energy));mean+=v[k];
    }
    for(float &a:v){a-=mean/Bands;sum+=a*a;}
    for(int k=0;k<Bands;k++)out.band[k]=int8_t(100*v[k]/sqrtf(sum));
  }
  float distance(const Word &a,const Word &b) {
    if(a.n*2<b.n || b.n*2<a.n)return 2;
    row[0]=0;
    for(unsigned j=1;j<=b.n;j++)row[j]=1e9f;
    for(unsigned i=1;i<=a.n;i++){
      float diag=row[0];row[0]=1e9f;
      for(unsigned j=1;j<=b.n;j++){
        int cost=0;
        for(int k=0;k<Bands;k++){
          int z=a.f[i-1].band[k]-b.f[j-1].band[k];cost+=z*z;
        }
        float prev=row[j];
        row[j]=cost+fminf(diag,fminf(prev,row[j-1])+800);
        diag=prev;
      }
    }
    return row[b.n]/(10000.f*(a.n+b.n));
  }
 public:
  bool enabled=false;
  static constexpr float threshold=.60f;
  unsigned trials=0,lastFrames=0;
  const char *reason="none";
  float gate()const{return fmaxf(3,noise*3);}
  unsigned frames()const{return heard.n;}
  unsigned length(unsigned i)const{return model[i].n;}
  float score=2;
  LocalWake(){
    for(int i=0;i<N;i++)window[i]=.5f-.5f*cosf(6.2831853f*i/N);
    for(int i=0;i<Bands*4;i++)coeff[i]=2*cosf(6.2831853f*(2+i+i*i/50)/N);
  }
  void reset(){
    pos=quiet=warm=ticks=voiced=heard.n=0;overflow=false;noise=3;
    memset(block,0,sizeof(block));memset(heard.f,0,sizeof(heard.f));
  }
  void clear(){enabled=false;reset();memset(model.data(),0,sizeof(model));}
  bool train(unsigned slot,const int16_t *pcm,unsigned samples){
    if(slot>=3 || !pcm || samples>32000 || samples<4096)return false;
    unsigned n=samples/N, first=n,last=0;
    float peak=0;
    for(unsigned i=0;i<n;i++)peak=fmaxf(peak,level(pcm+i*N));
    if(peak<10)return false;
    for(unsigned i=0;i<n;i++)if(level(pcm+i*N)>peak*.035f){
      if(first==n)first=i;
      last=i+1;
    }
    if(last<first+16)return false;
    Word &m=model[slot];m.n=last-first;
    for(unsigned i=first;i<last;i++)features(pcm+i*N,m.f[i-first]);
    return true;
  }
  bool ready()const{return model[0].n && model[1].n && model[2].n;}
  bool listen(int16_t x){
    block[pos++]=x;
    if(pos<N)return false;
    pos=0;
    float rms=level(block);
    if(warm<12){warm++;noise=.8f*noise+.2f*rms;return false;}
    if(rms>fmaxf(3,noise*3)){
      quiet=0;
    }else if(!heard.n){
      noise=.96f*noise+.04f*rms;return false;
    }else if(++quiet>=10){
      if(!overflow)heard.n-=9;
      score=2;
      if(!overflow && heard.n>=16 && ready())
        for(auto &m:model)score=fminf(score,distance(heard,m));
      ++trials;lastFrames=heard.n;
      reason=overflow?"overflow":heard.n<16?"short":!ready()?"missing":
             score>=2?"duration":score<threshold?"hit":"mismatch";
      heard.n=quiet=0;overflow=false;
      return score<threshold;
    }
    if(heard.n<Max)features(block,heard.f[heard.n++]);
    else overflow=true;
    return false;
  }
  enum End { Continue, Complete, Empty };
  void beginCommand(){pos=ticks=quiet=voiced=0;}
  End command(int16_t x){
    block[pos++]=x;
    if(pos<N)return Continue;
    pos=0;ticks++;
    if(level(block)>fmaxf(3,noise*2.5f)){voiced++;quiet=0;}
    else {quiet++;if(voiced<4 && quiet>4)voiced=0;}
    if(voiced>=4 && quiet>=32)return Complete;
    if(voiced<4 && ticks>=500)return Empty;
    return ticks>=1875?Complete:Continue;
  }
};
