#pragma once
struct cJSON {
  const char* valuestring=nullptr;
  int valueint=0;
  double valuedouble=0;
  cJSON *child=nullptr,*next=nullptr;
  explicit cJSON(int n):valueint(n),valuedouble(n){}
  explicit cJSON(cJSON* p):child(p){}
  explicit cJSON(const char* s):valuestring(s){}
};
inline bool cJSON_IsString(const cJSON* p){return p && p->valuestring;}
inline bool cJSON_IsArray(const cJSON* p){return p && p->child;}
inline bool cJSON_IsNumber(const cJSON* p){return p && !p->child && !p->valuestring;}
inline int cJSON_GetArraySize(const cJSON* p){
  int i=0;for(auto a=p?p->child:nullptr;a;a=a->next)++i;return i;
}
inline cJSON* cJSON_GetArrayItem(const cJSON* p,int i){
  auto a=p?p->child:nullptr;while(a && i-->0)a=a->next;return a;
}
#define cJSON_ArrayForEach(item,array) for(item=(array)->child;item;item=item->next)
