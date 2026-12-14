#include "ship_dynamics.h"

static_assert(sizeof(FCShipStage)==144 && sizeof(FCShipMass)==24 && sizeof(FCShipControl)==48
              && sizeof(FCShipArc)==88 && sizeof(FCShipMount)==176);

namespace {
constexpr double pi=3.14159265358979323846;

bool limits(const double* inertia,const FCShipControl& ctl,const double* n,
            double& rate,double& alpha) noexcept {
    const auto& [tx,ty,tz]=ctl.torque;
    const auto& [rx,ry,rz]=ctl.rate;
    if (!(tx>0 && ty>0 && tz>0 && rx>0 && ry>0 && rz>0)) return false;
    const double a=inertia[0], b=inertia[1], c=inertia[2];
    const double xy=inertia[3], xz=inertia[4], yz=inertia[5];
    if (n) {
        const double x=n[0], y=n[1], z=n[2];
        rate=1./std::hypot(x/rx,y/ry,z/rz);
        alpha=1./std::hypot((a*x+xy*y+xz*z)/tx,(xy*x+b*y+yz*z)/ty,(xz*x+yz*y+c*z)/tz);
    } else {
        // Worst direction in the transverse plane for the ignition reserve.
        const Vec u{a/tx,xy/ty,xz/tz}, v{xy/tx,b/ty,yz/tz};
        const double uu=dot(u,u), vv=dot(v,v);
        rate=std::min(rx,ry);
        alpha=1./std::sqrt(.5*(uu+vv+std::hypot(uu-vv,2.*dot(u,v))));
    }
    return rate>0 && std::isfinite(rate) && alpha>0 && std::isfinite(alpha);
}

double slew(double angle,double rate,double alpha,double& ramp) noexcept {
    if (angle<=1e-14) { ramp=0.; return 0.; }
    ramp=std::min(rate/alpha,std::sqrt(angle/alpha));
    return angle/(ramp ? ramp*alpha : rate)+ramp;
}
}

int the_orbit_game_fc_ship_sample(const FCShipMass* m,double fuel,const FCShipControl* ctl,
        double* out,size_t capacity,double* balances,size_t count) {
    if (!ship::valid(m) || !out || (capacity<13 && (capacity!=3 || ctl))
            || (balances ? count<m->count : count!=0)) return 1;
    double values[13]{};
    if (!ship::center(*m,fuel,values,capacity==3 ? nullptr : values+3)) return 9;
    if (ctl) {
        for (size_t i=0;i<3;++i) {
            Vec unit{};
            unit[i]=1.;
            double rate,ramp;
            if (!limits(values+3,*ctl,unit.data(),rate,values[9+i])) return 9;
            if (!i) values[12]=slew(pi/2.,rate,values[9],ramp);
        }
        if (!std::isfinite(values[12])) return 9;
    }
    if (balances) {
        for (size_t i=0;i<m->count;++i) {
            const auto& s=m->stages[i];
            balances[i]=std::min(s.initial,std::max(0.,fuel-s.base));
        }
    }
    std::copy_n(values,capacity==3 ? 3 : 13,out);
    return 0;
}

int the_orbit_game_fc_ship_centers(const FCShipMass* m,const double* fuels,size_t count,
                          double* out,size_t capacity) {
    if (!ship::valid(m) || !fuels || !out || count>capacity/3) return 1;
    for (size_t i=0;i<count;++i)
        if (!ship::center(*m,fuels[i],out+3*i)) return 9;
    return 0;
}

int the_orbit_game_fc_ship_turn(const FCShipMass* m,double fuel,const FCShipControl* ctl,
        const double* axis,double angle,double speed,double* out,size_t capacity) {
    if (!ship::valid(m) || !ctl || !out || capacity<5 || !(angle>=0 && speed>=0)
            || !std::isfinite(angle) || !std::isfinite(speed)) return 1;
    double center[3], inertia[6], result[5];
    if (!ship::center(*m,fuel,center,inertia) || !limits(inertia,*ctl,axis,result[0],result[1])) return 9;
    result[2]=slew(angle,result[0],result[1],result[3]);
    result[4]=speed/result[1];
    if (!ship::finite(result,5)) return 9;
    std::copy_n(result,5,out);
    return 0;
}

int the_orbit_game_fc_ship_arc(const FCShipArc* arc,double time,double* out,size_t capacity) {
    if (!arc || !out || capacity<7) return 1;
    return ship::sample_arc(*arc,time,out,out+4) ? 0 : 9;
}
