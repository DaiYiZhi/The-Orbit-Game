#include "mission.hpp"
#include "burn_interval.hpp"
#include "relative.hpp"
#include <algorithm>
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
        // A 60 degree free turn requires rp = mu / v-infinity squared.
        const auto free_turn=match_flyby({2.,0.,0.},{1.,std::sqrt(3.),0.},40.,2.,20.);
        near(free_turn.radius_m,10.);
        near(free_turn.turn_rad,pi/3.);
        near(free_turn.correction_m_s,0.);
        const auto limited=match_flyby({2.,0.,0.},{1.,std::sqrt(3.),0.},40.,14.,20.);
        near(limited.radius_m,14.);
        if (limited.maximum_rad>=limited.turn_rad || limited.correction_m_s<=0.)
            throw std::runtime_error("Required turn above limit was free");
        const auto distant=match_flyby({2.,0.,0.},{3.,0.,0.},40.,2.,20.);
        near(distant.radius_m,20.);
        near(distant.mismatch_m_s,1.);
        rejects([]{match_flyby({},{1.,0.,0.},1.,1.,2.);});
        rejects([]{match_flyby({1.,0.,0.},{1.,0.,0.},1.,3.,2.);});
        for (const double sign:{-1.,1.}) {
            const auto arc=lambert({1.,0.,0.},{0.,sign,0.},{0.,0.,1.},sign>0 ? pi/2. : 1.5*pi,1.);
            near(arc.leave[0],0.);
            near(arc.leave[1],1.);
            near(arc.arrive[0],-sign);
            near(arc.arrive[1],0.);
        }
        rejects([]{lambert({1.,0.,0.},{2.,0.,0.},{0.,0.,1.},3.,1.);});
        for (double angle:{1.e-5,1.e-6,1.e-7,1.e-8}) {
            const double r=1.e13,mu=1.3271244e20,v=std::sqrt(mu/r);
            auto arc=lambert({r,0.,0.},{r*std::cos(angle),r*std::sin(angle),0.},
                             {0.,0.,1.},angle*r/v,mu);
            if (std::hypot(arc.leave[0],arc.leave[1]-v)>.002)
                throw std::runtime_error("Lost precision on a short circular arc");
        }
        for (double epoch:{10.,86400.,1.e7,1.e8,6.e8}) {
            const double ve=1200.*9.80665;
            for (int i=1;i<=100;++i) {
                const double impulse=-12000.*ve*std::expm1(-.01*i/ve);
                const double dt=impulse/(120000.*(1.-1.e-8));
                for (auto interval:{burn_interval(epoch,dt,0.,epoch+1.),burn_interval(epoch-dt,dt,0.,epoch)})
                    if (impulse/interval.duration>120000.) throw std::runtime_error("Epoch rounding exceeds rating");
            }
        }
        // Circular orbits provide exact solutions for arbitrary full turns.
        for (std::size_t turns:{1u,2u,7u}) {
            LambertOptions options;
            options.min_revs=turns;
            options.max_revs=turns;
            options.retrograde=true;
            const auto secs=(2.*turns+.5)*pi;
            const auto arcs=solve_lambert({1.,0.,0.},{0.,1.,0.},{0.,0.,1.},secs,1.,options);
            const auto circle=std::find_if(arcs.begin(),arcs.end(),[](const auto& a){
                return std::abs(a.leave[0])<1.e-8 && std::abs(a.leave[1]-1.)<1.e-8;
            });
            if (circle==arcs.end() || !circle->branch.prograde || circle->branch.revolutions!=turns)
                throw std::runtime_error("Missing circular multi-revolution branch");
            near(circle->arrive[0],-1.);
            near(circle->minimum_radius_m,1.);
            near(circle->branch.sweep_rad,secs);
            near(circle->residual_s,0.);
            if (std::count_if(arcs.begin(),arcs.end(),[](const auto& x){return x.branch.prograde;})!=2)
                throw std::runtime_error("Missing second root");
            if (!solve_lambert({1.,0.,0.},{0.,1.,0.},{0.,0.,1.},.1,1.,options).empty())
                throw std::runtime_error("Impossible winding accepted");
            options.minimum_radius_m=1.01;
            if (!solve_lambert({1.,0.,0.},{0.,1.,0.},{0.,0.,1.},secs,1.,options).empty())
                throw std::runtime_error("Periapsis floor ignored");
        }
        const auto half=lambert({1.,0.,0.},{-1.,0.,0.},{0.,0.,1.},pi,1.);
        near(half.leave[1],1.);
        near(half.arrive[1],-1.);
        LambertOptions reverse;
        reverse.prograde=false;
        reverse.retrograde=true;
        const auto retro=solve_lambert({1.,0.,0.},{0.,-1.,0.},{0.,0.,1.},pi/2.,1.,reverse);
        if (retro.size()!=1 || retro[0].branch.prograde) throw std::runtime_error("Wrong orbit direction");
        near(retro.front().leave[1],-1.);
        const Row craft{1.,0.,0.,0.,1.,0.},target{0.,1.,0.,-1.,0.,0.};
        const auto times=phasing_times(craft,target,1.,0.,4.*pi);
        if (times.empty()) throw std::runtime_error("Missing phasing dates");
        near(times.front(),1.5*pi);
        const auto seeds=meeting_seeds({craft,target,craft,craft,{},{},1.,4.*pi},{});
        if (std::none_of(seeds.begin(),seeds.end(),[](const auto& s){
            return s.kind==SeedKind::Phasing && s.branch.revolutions==2;
        })) throw std::runtime_error("Missing same-point phasing ellipse");
        Matrix a{};
        for (int i=0;i<6;++i) a[i][5-i]=i+1.;
        const auto v=correction(a,{1.,4.,9.,16.,25.,36.});
        for (int i=0;i<6;++i) near(v[i],6.-i);
        rejects([]{correction({},{});});
        rejects([]{solve({},[]{});});
        if (search_workers(1)!=1 || search_workers(0)<1 || search_workers(0)>8 ||
            search_workers(16)>16) throw std::runtime_error("Invalid worker limit");
        rejects([]{search_workers(17);});
    } catch (const std::exception& e) {
        std::cerr<<"Orbital planner: "<<e.what()<<'\n';
        return 1;
    }
}
