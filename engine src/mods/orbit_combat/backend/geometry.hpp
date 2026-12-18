#pragma once
#include <orbit/engine.hpp>
#include <algorithm>
#include <cmath>
#include <stdexcept>

namespace combat {
using orbit::Vec3;
using orbit::Row;
using orbit::Quaternion;
using orbit::State;
using orbit::BodySpec;
using std::string;
constexpr double pi=3.14159265358979323846, rad=pi/180.;
constexpr double G=6.67430e-11;
inline Vec3 operator+(Vec3 a,Vec3 b) {return {a[0]+b[0],a[1]+b[1],a[2]+b[2]};}
inline Vec3 operator-(Vec3 a,Vec3 b) {return {a[0]-b[0],a[1]-b[1],a[2]-b[2]};}
inline Vec3 operator*(Vec3 a,double k) {return {a[0]*k,a[1]*k,a[2]*k};}
inline double dot(Vec3 a,Vec3 b) {return a[0]*b[0]+a[1]*b[1]+a[2]*b[2];}
inline Vec3 cross(Vec3 a,Vec3 b) {
    return {a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]};
}
inline double length(Vec3 a) {return std::sqrt(dot(a,a));}
inline Vec3 unit(Vec3 a,Vec3 fallback={0.,0.,1.}) {
    double n=length(a);
    return n>1e-10 ? a*(1./n) : fallback;
}
inline Vec3 pos(const Row& r) {return {r[0],r[1],r[2]};}
inline Vec3 vel(const Row& r) {return {r[3],r[4],r[5]};}
inline Row row(Vec3 p,Vec3 v) {return {p[0],p[1],p[2],v[0],v[1],v[2]};}
inline double angle(Vec3 a,Vec3 b) {return std::atan2(length(cross(a,b)),dot(a,b));}
inline Vec3 normal(Vec3 a) {
    return unit(cross(a,std::abs(a[2])<.9?Vec3{0,0,1}:Vec3{1,0,0}));
}
inline Vec3 slew(Vec3 a,Vec3 b,double arc) {
    if (angle(a,b)<=arc) return b;
    return a*std::cos(arc)+unit(b-a*dot(a,b),normal(a))*std::sin(arc);
}
inline Vec3 rotate(Quaternion q,Vec3 v) {
    Vec3 u{q[0],q[1],q[2]};
    return v+cross(u,cross(u,v)+v*q[3])*2.;
}
inline Vec3 local(Quaternion q,Vec3 v) {
    q[3]=-q[3];
    return rotate(q,v);
}
// Shortest rotation between two axes, with a stable choice at opposition.
inline Quaternion align(Vec3 axis,Vec3 direction) {
    auto u=unit(cross(axis,direction),normal(axis));
    auto half=.5*angle(axis,direction);
    u=u*std::sin(half);
    return {u[0],u[1],u[2],std::cos(half)};
}
inline std::size_t index(const State& s,const string& id) {
    auto it=std::find(s.ids.begin(),s.ids.end(),id);
    if (it==s.ids.end()) throw std::logic_error("Missing orbit body");
    return static_cast<std::size_t>(it-s.ids.begin());
}
inline const Row& at(const State& s,const string& id) {return s.rows.at(index(s,id));}
inline BodySpec particle(const string& id,const Row& r,double mass=1.) {
    BodySpec b;
    b.id=id;
    b.position_m=pos(r);
    b.velocity_m_s=vel(r);
    b.inertial_mass_kg=mass;
    return b;
}
inline double closing(const Row& from,const Row& to) {
    return dot(unit(pos(to)-pos(from)),vel(from)-vel(to));
}
inline double closest_time(Vec3 r,Vec3 v) {
    return -dot(r,v)/std::max(1e-12,dot(v,v));
}
} // namespace combat
