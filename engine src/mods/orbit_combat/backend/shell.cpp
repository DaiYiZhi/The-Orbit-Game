#include "shell.hpp"

namespace combat {

void Shell::seed() {
    open.clear();
    for (std::uint8_t face=0;face<6;++face) open.push_back({0,0,face,0});
    remaining=emitted;
}

double kinetic_scale(double speed) {
    const auto ratio=speed/7200.;
    return std::clamp(ratio*ratio,.12,6.);
}

namespace {
Vec3 direction(const Patch& p,double h) {
    const auto x=(2.*p.x+1.)*h-1.,y=(2.*p.y+1.)*h-1.;
    Vec3 v{};
    v[p.face/2]=p.face%2?-1.:1.;
    v[(p.face/2+1)%3]=x;
    v[(p.face/2+2)%3]=y;
    return unit(v);
}
double corner(double x,double y) {
    return std::atan2(x*y,std::sqrt(1.+x*x+y*y));
}
double solid_angle(const Patch& p,double h) {
    const double x=2.*p.x*h-1.,y=2.*p.y*h-1.,d=2.*h;
    return (corner(x+d,y+d)-corner(x,y+d))-(corner(x+d,y)-corner(x,y));
}

// An ellipsoid is transformed to a unit sphere in body coordinates. This
// computes statistical fluence only and does not create contact events.
struct Silhouette {
    Vec3 p,d,scale,velocity;
    Quaternion pose;
    double bound;
    Dose entering,leaving;

    Vec3 body(Vec3 r) const {
        auto v=local(pose,r);
        for (int k=0;k<3;++k) v[k]*=scale[k];
        return v;
    }
    Silhouette(const Receiver& t,double dt):scale{2./t.size[0],2./t.size[1],2./t.size[2]},
        velocity(t.delta*(1./dt)),pose(t.orientation),bound(std::max({scale[0],scale[1],scale[2]})),
        entering{t.slot,0.,0.,0.},leaving{t.slot,0.,0.,0.} {
        p=body(t.start);
        d=body(t.delta);
    }
};
struct Exposure {
    Shell& shell;
    std::vector<Silhouette> targets;
    std::vector<Patch> next;
    double radius,growth;
    // Splitting refines solid angle, not time. For each angular sample,
    // solve the entire time interval including a fly-through between frames.
    bool visit(Patch cell) {
        constexpr double root2=1.4142135623730951;
        const double h=std::ldexp(1.,-int(cell.depth));
        const auto axis=direction(cell,h);
        Silhouette* first=nullptr;
        double earliest=2.;
        std::size_t possible=0,interior=0;
        for (auto& hull:targets) {
            const auto ray=hull.body(axis);
            const auto a=hull.p-ray*radius,b=hull.d-ray*growth;
            // The normalization of a cube face has derivative norm <= 1.
            // Bound the whole patch by a disc growing with the shell. The
            // minimum of this quadratic rejects patches missed throughout.
            const double slope=root2*h*hull.bound,base=1.+slope*radius,rate=slope*growth;
            const double aa=dot(a,a),ab=dot(a,b),bb=dot(b,b);
            const double A=bb-rate*rate,B=ab-base*rate,C=aa-base*base;
            const double q=A>0.?std::clamp(-B/A,0.,1.):(A+2.*B<0.?1.:0.);
            if ((A*q+2.*B)*q+C>1.e-12*(1.+aa+bb)) continue;
            ++possible;
            const double u=bb>0.?std::clamp(-ab/bb,0.,1.):0.;
            const auto closest=a+b*u;
            const double gap=length(closest);
            if (gap>1.) continue;
            if (gap+slope*(radius+growth*u)<=1.) ++interior;
            double entry=0.;
            if (aa>1.) {
                const double disc=ab*ab-bb*(aa-1.);
                if (ab>=0.) continue;
                entry=std::clamp((aa-1.)/(-ab+std::sqrt(std::max(0.,disc))),0.,1.);
            }
            if (entry<earliest) {first=&hull;earliest=entry;}
        }
        if (!possible) {next.push_back(cell);return false;}
        // Refine at the edge of every possible foreground occluder,
        // even if the entire patch already lies on a larger rear hull.
        if (cell.depth<12 && !(interior==possible && cell.depth>=(possible==1?4:6))) {
            const auto base=next.size();
            bool consumed=false;
            for (unsigned i=0;i<4;++i) {
                const Patch child{std::uint16_t(2*cell.x+(i&1)),std::uint16_t(2*cell.y+(i>>1)),
                                  cell.face,std::uint8_t(cell.depth+1)};
                if (visit(child)) consumed=true;
            }
            if (!consumed) {
                next.resize(base);
                next.push_back(cell);
            }
            return consumed;
        }
        if (!first) {next.push_back(cell);return false;}
        // Integrate each direction once. The first opaque hull shadows
        // all later hulls on that direction, including in subsequent ticks.
        const double amount=std::min(shell.remaining,shell.emitted*solid_angle(cell,h)/(4.*pi));
        shell.remaining=std::max(0.,shell.remaining-amount);
        // A fast target can exit the far side after traversing the void.
        // Preserve the two distinct arrival epochs and relative energies.
        auto& dose=dot(first->velocity,axis)>shell.speed?first->leaving:first->entering;
        dose.time+=earliest*amount;
        dose.fragments+=amount;
        dose.damage+=amount*shell.power*kinetic_scale(length(axis*shell.speed-first->velocity));
        return true;
    }
};

} // namespace

std::vector<Dose> sweep_shell(Shell& shell,double from,double until,const std::vector<Receiver>& candidates) {
    if (until<=from || shell.open.empty() || candidates.empty()) return {};
    const auto r0=shell.radius(from),r1=shell.radius(until);
    if (r1<=r0) return {};
    const double duration=until-from;
    Exposure sweep{shell,{},{},r0,r1-r0};
    for (const auto& candidate:candidates) {
        const auto& size=candidate.size;
        const double bound=.5*std::max({size[0],size[1],size[2]});
        const auto a=candidate.start,b=candidate.delta;
        const double u=std::clamp(closest_time(a,b),0.,1.);
        // Never re-illuminate a hull wholly inside the hollow shell.
        if (length(a+b*u)>r1+bound || std::max(length(a),length(a+b))+bound<r0) continue;
        sweep.targets.emplace_back(candidate,duration);
    }
    if (sweep.targets.empty()) return {};
    sweep.next.reserve(shell.open.size());
    for (auto cell:shell.open) sweep.visit(cell);
    shell.open.swap(sweep.next);
    std::vector<Dose> doses;
    for (auto& t:sweep.targets) for (auto d:{t.entering,t.leaving}) if (d.fragments>0.) {
        d.time=from+duration*d.time/d.fragments;
        doses.push_back(d);
    }
    return doses;
}
} // namespace combat
