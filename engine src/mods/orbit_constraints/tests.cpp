#include "orbit_constraints.hpp"

#include <algorithm>
#include <cmath>
#include <iostream>
#include <stdexcept>

namespace {
using namespace orbit;
using namespace orbit::constraints;

void check(bool ok,const char* message) {
    if (!ok) throw std::runtime_error(message);
}
void near(double a,double b,double tolerance=1.e-8) {
    check(std::abs(a-b)<=tolerance,"Local constraint result outside tolerance");
}
double distance(Vec3 a,Vec3 b) {
    return std::hypot(a[0]-b[0],a[1]-b[1],a[2]-b[2]);
}
void conserved(const Totals& before,const Totals& after) {
    near(before.mass_kg,after.mass_kg);
    near(distance(before.momentum_kg_m_s,after.momentum_kg_m_s),0.);
    near(distance(before.angular_momentum_kg_m2_s,after.angular_momentum_kg_m2_s),0.,1.e-7);
}
template<class Fn> void rejects(Fn fn) {
    try { fn(); } catch (const std::exception&) { return; }
    throw std::runtime_error("Constraint input unexpectedly accepted");
}

Rig fixture(bool armed=false,double restitution=.5) {
    auto sample=[](const char* id, double sign) {
        BodySpec b;
        b.id=id;
        b.inertial_mass_kg=1000.;
        b.radius_m=2.;
        b.position_m={-4.25*sign,0.,0.};
        b.velocity_m_s={.1*sign,0.,0.};
        b.orientation_xyzw={0.,-sign*std::sqrt(.5),0.,std::sqrt(.5)};
        b.inertia_kg_m2=Tensor{1600.,1600.,1600.,0.,0.,0.};
        return Member{b,{{"hull",{},2.,false},{"port",{0.,0.,-3.},.25,true}}};
    };
    Policy policy;
    policy.restitution=restitution;
    Rig pair(sample("SC-01",1.),sample("SC-02",-1.),policy);
    pair.set_armed(armed);
    return pair;
}

void exercise(const WorldSpec& spec) {
    auto demo=fixture();
    rejects([&]{ demo.separate(); });
    near(distance(demo.center_m(0,"port"),demo.center_m(1,"port")),2.5);
    const auto old=demo.totals();
    check(demo.advance_to(9.,spec).empty(),"Jolt hit before approach");
    auto armed=demo;
    const auto hits=demo.advance_to(12.,spec);
    check(hits.size()==1 && hits[0].first_shape=="port" && hits[0].second_shape=="port" &&
          !hits[0].locked && !demo.locked(),"Unarmed bounce failed");
    near(hits[0].time_s,10.,2.e-6);
    near(hits[0].closing_m_s,.2);
    near(hits[0].impulse_ns,150.);
    near(demo.bodies()[0].velocity_m_s[0],-.05);
    near(demo.totals().kinetic_j,2.5);
    conserved(old,demo.totals());

    armed.set_armed(true);
    const auto capture=armed.advance_to(12.,spec);
    check(capture.size()==1 && capture[0].locked && armed.locked() && !armed.armed(),"Lock failed");
    near(capture[0].time_s,10.,2.e-6);
    near(armed.totals().kinetic_j,0.);
    conserved(old,armed.totals());
    rejects([&]{ armed.set_armed(true); });
    rejects([&]{ armed.separate(-.2); });
    check(armed.advance_to(23.,spec).empty(),"Duplicate hit while locked");
    near(distance(armed.center_m(0,"port"),armed.center_m(1,"port")),.5,1.e-6);
    armed.separate();
    check(!armed.locked() && !armed.armed(),"Release failed");
    conserved(old,armed.totals());
    near(armed.totals().kinetic_j,10.);
    check(armed.advance_to(28.,spec).empty(),"Duplicate hit after release");
    near(distance(armed.center_m(0,"port"),armed.center_m(1,"port")),1.5,1.e-6);
}

void unequal_mass_rotating_joint(const WorldSpec& spec) {
    const auto original=fixture();
    auto bodies=original.bodies();
    bodies[1].inertial_mass_kg=3000.;
    bodies[1].inertia_kg_m2=Tensor{4800.,4700.,4600.,15.,0.,0.};
    bodies[1].position_m[1]=.005;
    Rig pair({bodies[0],original.shapes(0)},{bodies[1],original.shapes(1)});
    pair.set_armed(true);
    const auto initial=pair.totals();
    const auto hits=pair.advance_to(12.,spec);
    check(hits.size()==1 && pair.locked(),"Offset port pair failed to lock");
    const auto after=pair.totals();
    conserved(initial,after);
    check(after.kinetic_j<initial.kinetic_j,"An inelastic capture gained energy");
    const auto first=pair.bodies();
    const auto span=distance(first[0].position_m,first[1].position_m);
    pair.advance_to(112.,spec);
    const auto last=pair.bodies();
    near(distance(last[0].position_m,last[1].position_m),span);
    check(std::abs(last[0].position_m[1]-first[0].position_m[1])>1.e-4,"Joint spin vanished");
    near(after.kinetic_j,pair.totals().kinetic_j);
    conserved(initial,pair.totals());
    pair.separate(.1);
    conserved(initial,pair.totals());
    check(pair.totals().kinetic_j>after.kinetic_j,"Separation actuator failed");
}

void composite_and_spin(const WorldSpec& spec) {
    const auto original=fixture();
    const auto bodies=original.bodies();
    Member a{bodies[0],original.shapes(0)}, b{bodies[1],original.shapes(1)};
    // These non-port bumps meet before the facing mating spheres.
    a.shapes.push_back({"bumper",{0.,.8,-3.6},.25,false});
    b.shapes.push_back({"bumper",{0.,.8,-3.6},.25,false});
    Policy policy;
    policy.restitution=1.;
    Rig tilted(a,b,policy);
    tilted.set_armed(true);
    const auto before=tilted.totals();
    auto hits=tilted.advance_to(4.01,spec);
    check(hits.size()==1 && hits.front().first_shape=="bumper" && !tilted.locked(),
          "Compound shape selection failed");
    near(hits.front().time_s,4.,2.e-6);
    check(std::abs(tilted.bodies().at(0).angular_velocity_rad_s[0])>.001,
          "An off-center impact failed to produce spin");
    conserved(before,tilted.totals());
    near(before.kinetic_j,tilted.totals().kinetic_j);

    a.body.velocity_m_s[1]=.01;
    policy.friction=.35;
    Rig rough(a,b,policy);
    const auto incident=rough.totals();
    check(!rough.advance_to(4.1,spec).empty(),"Expected a glancing impact");
    check(rough.totals().kinetic_j<incident.kinetic_j,"Expected slip dissipation");
    conserved(incident,rough.totals());
}

void coupled_impact(const WorldSpec& spec) {
    auto make=[](double sign,bool spinning) {
        Member m;
        m.body.id=sign>0.?"a":"b";
        m.body.inertial_mass_kg=1000.;
        m.body.inertia_kg_m2=Tensor{100.,100.,100.,0.,0.,0.};
        if (spinning) {
            m.body.position_m[0]=50.*sign;
            m.body.angular_velocity_rad_s[2]=2.2*2.*std::acos(-1.)/60.;
            for (int i=0;i<128;++i)
                m.shapes.push_back({"s"+std::to_string(i),{.1,0.,.1*i},.01,false});
        } else {
            m.body.position_m={-2.*sign,-sign,0.};
            m.body.velocity_m_s[0]=.5*sign;
            m.shapes.push_back({"surface",{sign,sign,0.},1.,false});
        }
        return m;
    };
    for (double friction:{0.,.2,.6}) {
        Policy p;
        p.friction=friction;
        p.restitution=0.;
        Rig r(make(1.,false),make(-1.,false),p);
        auto before=r.totals();
        const auto hits=r.advance_to(.0001,spec);
        check(hits.size()==1 && hits[0].time_s==0.,"Repeated zero-time contact");
        conserved(before,r.totals());
        check(r.totals().kinetic_j<=before.kinetic_j,"Friction gained energy");
    }
    Rig pair(make(1.,true),make(-1.,true));
    check(pair.advance_to(30.,spec).empty() && pair.time_s()==30.,"Valid compound spin rejected");
}

void reject_and_rollback(const WorldSpec& spec) {
    rejects([]{ fixture(false,1.1); });
    auto demo=fixture(true);
    auto data=demo.bodies();
    Member a{data[0],demo.shapes(0)},b{data[1],demo.shapes(1)};
    Policy slow;
    slow.max_closing_m_s=.05;
    Rig pair(a,b,slow);
    pair.set_armed(true);
    const auto hits=pair.advance_to(11.,spec);
    check(hits.size()==1 && !pair.locked(),"Capture above closing-speed limit");
    Policy strict;
    strict.max_angle_rad=.001;
    auto unmatched=b;
    unmatched.body.position_m[1]=.005;
    Rig oblique(a,unmatched,strict);
    oblique.set_armed(true);
    const auto angled=oblique.advance_to(11.,spec);
    check(angled.size()==1 && !oblique.locked(),"Oblique contact ignored the alignment limit");
    a.shapes.push_back(a.shapes.front());
    rejects([&]{ Rig bad(a,b); });
    rejects([&]{ demo.advance_to(11.,WorldSpec{}); });
    auto failed=spec;
    failed.jolt_executable="/dev/null/missing-JoltConsumer";
    rejects([&]{ demo.advance_to(11.,failed); });
    near(demo.time_s(),0.);
    check(demo.armed() && !demo.locked(),"Failure changed authorization");
    near(distance(demo.center_m(0,"port"),demo.center_m(1,"port")),2.5);
    check(demo.advance_to(11.,spec).at(0).locked,"Retry after failure did not capture");
}
} // namespace

int main(int argc,char** argv) {
    try {
        WorldSpec spec;
        spec.contacts=true;
        if (argc>1) spec.jolt_executable=argv[1];
        exercise(spec);
        unequal_mass_rotating_joint(spec);
        composite_and_spin(spec);
        coupled_impact(spec);
        reject_and_rollback(spec);
        std::cout << "Jolt compound pair, response, locking, separation and rollback passed\n";
    } catch (const std::exception& error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
