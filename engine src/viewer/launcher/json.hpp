#pragma once
// Bounded, duplicate-rejecting JSON reader shared in origin with the original
// Orbit tools. The client requires no engine or ephemeris headers.
#include <cctype>
#include <charconv>
#include <cmath>
#include <map>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace viewer {
struct Json {
    char kind = 'n';
    double number = 0;
    bool integer = false;
    std::string text;
    std::map<std::string, Json> object;
    std::vector<Json> array;
    const Json& at(const std::string& key) const {
        if(kind!='o' || !object.count(key)) throw std::invalid_argument("Missing JSON field: "+key);
        return object.at(key);
    }
    double numeric() const {
        if(kind!='d') throw std::invalid_argument("JSON field must be numeric");
        return number;
    }
    const std::string& string() const {
        if(kind!='s') throw std::invalid_argument("JSON field must be a string");
        return text;
    }
};
class JsonParser {
    const std::string& s; size_t p=0;
    [[noreturn]] void bad() const { throw std::invalid_argument("Invalid JSON document"); }
    void space() { while(p<s.size() && (s[p]==' ' || s[p]=='\n' || s[p]=='\r' || s[p]=='\t')) ++p; }
    unsigned hex4() {
        unsigned v=0;
        for(int i=0;i<4;++i) {
            if(p==s.size()) bad();
            char c=s[p++];
            unsigned n=c>='0'&&c<='9'?c-'0':c>='a'&&c<='f'?c-'a'+10:c>='A'&&c<='F'?c-'A'+10:16;
            if(n==16) bad();
            v=16*v+n;
        }
        return v;
    }
    std::string string() {
        if(p==s.size() || s[p++]!='"') bad();
        std::string out;
        while(p<s.size()) {
            unsigned char c=s[p++];
            if(c=='"') return out;
            if(c<32) bad();
            if(c!='\\') {
                const size_t begin=p-1;
                if(c>=0x80) {
                    if(c<0xc2 || c>0xf4) bad();
                    const size_t tail=c<0xe0?1:c<0xf0?2:3;
                    if(tail>s.size()-p) bad();
                    const auto first=static_cast<unsigned char>(s[p]);
                    if((c==0xe0 && first<0xa0) || (c==0xed && first>=0xa0) ||
                       (c==0xf0 && first<0x90) || (c==0xf4 && first>=0x90)) bad();
                    for(size_t i=0;i<tail;++i)
                        if((static_cast<unsigned char>(s[p++]) & 0xc0)!=0x80) bad();
                }
                out.append(s,begin,p-begin);
                continue;
            }
            if(p==s.size()) bad();
            c=s[p++];
            if(c=='"'||c=='\\'||c=='/') out.push_back(char(c));
            else if(c=='b') out.push_back('\b'); else if(c=='f') out.push_back('\f');
            else if(c=='n') out.push_back('\n'); else if(c=='r') out.push_back('\r'); else if(c=='t') out.push_back('\t');
            else if(c=='u') {
                unsigned v=hex4();
                if(v>=0xd800 && v<=0xdbff) {
                    if(p+2>s.size() || s.substr(p,2)!="\\u") bad();
                    p+=2;
                    unsigned low=hex4(); if(low<0xdc00 || low>0xdfff) bad();
                    v=0x10000+((v-0xd800)<<10)+low-0xdc00;
                } else if(v>=0xdc00 && v<=0xdfff) bad();
                if(v<0x80) out.push_back(char(v));
                else {
                    if(v>=0x10000) out.push_back(char(0xf0|(v>>18)));
                    if(v>=0x800) out.push_back(char((v>=0x10000?0x80:0xe0)|((v>>12)&(v>=0x10000?63:15))));
                    out.push_back(char((v>=0x800?0x80:0xc0)|((v>>6)&(v>=0x800?63:31))));
                    out.push_back(char(0x80|(v&63)));
                }
            } else bad();
        }
        bad();
    }
    Json value(unsigned depth) {
        if(depth>32) bad();
        space();
        if(p==s.size()) bad();
        Json out; char c=s[p];
        if(c=='"') {out.kind='s';out.text=string();return out;}
        if(c=='{' || c=='[') {
            ++p; out.kind=c=='{'?'o':'a'; char end=c=='{'?'}':']'; space();
            if(p<s.size() && s[p]==end) {++p;return out;}
            while(true) {
                space();
                if(c=='{') {
                    std::string key=string(); space(); if(p==s.size() || s[p++]!=':') bad();
                    if(!out.object.emplace(key,value(depth+1)).second) bad();
                } else out.array.push_back(value(depth+1));
                space(); if(p==s.size()) bad(); char next=s[p++];
                if(next==end) return out;
                if(next!=',') bad();
            }
        }
        for(const auto& literal: {std::string("null"),std::string("true"),std::string("false")})
            if(s.compare(p,literal.size(),literal)==0) {p+=literal.size();out.kind=literal[0];return out;}
        const size_t begin=p;
        if(s[p]=='-') ++p;
        if(p==s.size() || !std::isdigit((unsigned char)s[p])) bad();
        if(s[p]=='0') ++p; else while(p<s.size() && std::isdigit((unsigned char)s[p])) ++p;
        if(p<s.size() && s[p]=='.') {
            ++p; size_t digits=p; while(p<s.size() && std::isdigit((unsigned char)s[p])) ++p; if(digits==p) bad();
        }
        if(p<s.size() && (s[p]=='e'||s[p]=='E')) {
            ++p; if(p<s.size() && (s[p]=='+'||s[p]=='-')) ++p;
            size_t digits=p; while(p<s.size() && std::isdigit((unsigned char)s[p])) ++p; if(digits==p) bad();
        }
        out.kind='d';
        const auto token=s.substr(begin,p-begin);
        out.integer=token.find_first_of(".eE")==std::string::npos;
        const auto parsed=std::from_chars(token.data(),token.data()+token.size(),out.number);
        if(parsed.ec!=std::errc{} || parsed.ptr!=token.data()+token.size() || !std::isfinite(out.number)) bad();
        return out;
    }
public:
    explicit JsonParser(const std::string& input):s(input){}
    Json parse() {Json out=value(0);space();if(p!=s.size()) bad();return out;}
};
} // namespace viewer
