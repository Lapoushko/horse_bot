#pragma once
#include <esp_rom_crc.h>

struct PcmRing {
  static constexpr unsigned capacity=960000;
  unsigned allocated=0;
  uint8_t *data=nullptr;
  unsigned total=0, received=0, consumed=0, group=0, threshold=0;
  unsigned long touched=0;
  bool paused=false;
  void clear() {
    free(data);
    *this=PcmRing{};
  }
  unsigned credit() const { return min(total-received,allocated-(received-consumed)); }
  bool ready() const { return received==total || received-consumed>=threshold; }
  int16_t sample(unsigned index) const {
    return reinterpret_cast<const int16_t*>(data)[index%(allocated/2)];
  }
  bool push(unsigned offset,const uint8_t *src,unsigned n,uint32_t crc) {
    if(offset!=received || !n || n%2 || n>credit() ||
       esp_rom_crc32_le(0,src,n)!=crc) return false;
    unsigned pos=received%allocated, first=min(n,allocated-pos);
    memcpy(data+pos,src,first);
    memcpy(data,src+first,n-first);
    received+=n;
    touched=millis();
    ++group;
    return true;
  }
};
