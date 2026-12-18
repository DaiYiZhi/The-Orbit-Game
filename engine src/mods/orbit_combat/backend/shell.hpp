#pragma once
#include "geometry.hpp"
#include <cstdint>

namespace combat {
// One active patch is a still unspent solid angle, never a particle.
// Six gnomonic faces partition all directions without a pole singularity.
struct Patch {
    std::uint16_t x=0,y=0;
    std::uint8_t face=0,depth=0;
};
struct Shell {
    string id,owner,missile;
    Row motion{};
    double epoch=0.,speed=0.,range=0.,power=0.,emitted=0.,remaining=0.;
    std::vector<Patch> open;
    double end() const {return epoch+range/speed;}
    double radius(double time) const {return std::clamp((time-epoch)*speed,0.,range);}
    void seed();
};
struct Receiver {
    // Target centre relative to the translating shell centre (metres).
    Vec3 start,delta,size;
    Quaternion orientation;
    std::size_t slot;
};
struct Dose {
    std::size_t slot;
    double time,fragments,damage;
};
double kinetic_scale(double speed);
std::vector<Dose> sweep_shell(Shell&,double from,double until,const std::vector<Receiver>&);
} // namespace combat
