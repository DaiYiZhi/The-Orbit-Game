#include "mission.hpp"
#include <cmath>
#include <iostream>
#include <stdexcept>

namespace {
using namespace orbit_planner;
void near(double actual,double expected) {
    if (!(std::abs(actual-expected)<1.e-8)) throw std::runtime_error("Unexpected transfer solution");
}
template<class F> void rejects(F fn) {
    try { fn(); } catch (const std::invalid_argument&) { return; }
    throw std::runtime_error("Invalid transfer was accepted");
}
}
int main() {
    try {
        // Quarter-orbit and long-way arcs with analytic circular solutions.
        const double pi=std::acos(-1.);
        for (const double sign:{-1.,1.}) {
            const auto arc=lambert({1.,0.,0.},{0.,sign,0.},{0.,0.,1.},sign>0 ? pi/2. : 1.5*pi,1.);
            near(arc.leave[0],0.);
            near(arc.leave[1],1.);
            near(arc.arrive[0],-sign);
            near(arc.arrive[1],0.);
        }
        rejects([]{lambert({1.,0.,0.},{2.,0.,0.},{0.,0.,1.},3.,1.);});
        Matrix a{};
        for (int i=0;i<6;++i) a[i][5-i]=i+1.;
        const auto v=correction(a,{1.,4.,9.,16.,25.,36.});
        for (int i=0;i<6;++i) near(v[i],6.-i);
        rejects([]{correction({},{});});
        rejects([]{solve({},[]{});});
    } catch (const std::exception& e) {
        std::cerr<<"Orbital planner: "<<e.what()<<'\n';
        return 1;
    }
}
