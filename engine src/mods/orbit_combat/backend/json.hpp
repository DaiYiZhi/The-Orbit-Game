#pragma once
#include "geometry.hpp"
#include <rail_metadata.h>
#include <charconv>
#include <string_view>

namespace combat {
using the_orbit_game_rail::Json;
using the_orbit_game_rail::JsonParser;
struct Refusal : std::runtime_error {using std::runtime_error::runtime_error;};
inline void check(bool ok,const char* message="指令或参数无效") {
    if (!ok) throw Refusal(message);
}
inline bool has(const Json& v,const string& key) {return v.object.count(key)!=0;}
inline double bounded(const Json& j,double lo,double hi) {
    double x=j.numeric();
    check(x>=lo && x<=hi,"数值超出允许范围");
    return x;
}
inline int integer(const Json& j,int lo,int hi) {
    auto x=bounded(j,lo,hi);
    check(std::floor(x)==x,"数量必须是整数");
    return static_cast<int>(x);
}
inline bool boolean(const Json& j) {
    check(j.kind=='t'||j.kind=='f');
    return j.kind=='t';
}
inline Vec3 vector3(const Json& j,double bound) {
    check(j.kind=='a' && j.array.size()==3);
    return {bounded(j.array[0],-bound,bound),bounded(j.array[1],-bound,bound),bounded(j.array[2],-bound,bound)};
}
inline string num(double n) {
    char b[48];
    auto result=std::to_chars(b,b+sizeof b,n,std::chars_format::general);
    if (!std::isfinite(n)||result.ec!=std::errc{}) throw std::logic_error("Invalid combat readout");
    return {b,result.ptr};
}
inline string flag(bool v) {return v?"true":"false";}
inline string quote(std::string_view s) {
    string out="\"";
    for (unsigned char c:s) {
        if (c=='"'||c=='\\') out+='\\';
        if (c<32) {
            static constexpr char hex[]="0123456789abcdef";
            out+="\\u00";
            out+=hex[c>>4];
            out+=hex[c&15];
        } else out+=static_cast<char>(c);
    }
    return out+'"';
}
template<class Range,class F> string list(const Range& items,F f) {
    string out="[";
    for (const auto& x:items) {
        if (out.size()>1) out+=',';
        out+=f(x);
    }
    return out+']';
}
inline string xyz(Vec3 v) {return list(v,num);}
inline string stringify(const Json& j) {
    switch (j.kind) {
        case 's':return quote(j.string());
        case 't':return "true";
        case 'f':return "false";
        case 'd':return num(j.numeric());
        case 'a':return list(j.array,stringify);
        case 'o': {
            string out="{";
            for (const auto& [k,x]:j.object) {
                if (out.size()>1) out+=',';
                out+=quote(k)+":"+stringify(x);
            }
            return out+"}";
        }
        default:return "null";
    }
}
} // namespace combat
