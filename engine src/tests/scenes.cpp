#include "scenes.hpp"

#include <algorithm>
#include <cmath>
#include <iostream>
#include <stdexcept>
#include <utility>

namespace {
using namespace orbit;
using namespace orbit_game;

void check(bool valid, const char* reason) {
    if (!valid) throw std::runtime_error(reason);
}
template<class Fn>
void rejects(Fn fn) {
    try { fn(); } catch (const std::exception&) { return; }
    throw std::runtime_error("Invalid resource request accepted");
}
void near(double x, double y, double tolerance=1e-7) {
    check(std::abs(x-y)<=tolerance,"Initial conditions disagree");
}
void position(const BodySpec& body,const Vec3& expected) {
    for (int j=0;j<3;++j) near(body.position_m[j],expected[j]);
}

void check_deployment(Deployment d) {
    const auto& level=d.scene.id;
    const bool practice=level=="tutorial";
    check(d.scene.available && d.ships.size()==size_t(d.scene.count),"Invalid ship count");
    check(d.spec.mode==(practice?Mode::NBody:Mode::Rail),"Unexpected scenario type");
    check(d.pilot=="SC-01" && d.bodies.size()==d.ships.size()+size_t(practice),"Invalid roster");
    if (!practice) check(d.spec.origin.has_value() && d.spec.rail_sha256.size()==64,"Missing Rail identity");
    for (const auto& b:d.bodies) {
        if (b.id=="moon") continue;
        const auto& ship=d.ships.at(b.id);
        check(d.primaries.count(b.id) && !d.names.at(b.id).empty(),"Missing metadata");
        near(ship.dry_kg,4000.);
        near(ship.fuel_kg,8000.);
        near(ship.isp_s,1200.);
        near(ship.thrust_n,120000.);
        near(b.inertial_mass_kg,12000.);
        near(b.gravity_mass_kg,0.);
        double norm=0;
        for (double x:b.orientation_xyzw) norm+=x*x;
        near(norm,1.,1e-12);
    }

    // Independent deterministic fixture values for both the alternating
    // single-primary draws and the multi-region shuffled shell assignment.
    if (level=="solar" || level=="ferry") {
        position(d.bodies.at(level=="solar"?2:0),{-3490333.495098695,5970937.973239657,1425625.228904361});
    } else if (level=="stress") {
        check(d.ships.size()==2000 && d.primaries.at("SC-501")=="moon","Stress regions");
        position(d.bodies.at(2),{-6513593.579992074,-40715.60560449022,-3763903.547402125});
    } else if (level=="stress-burn") {
        check(d.ships.size()==1000 && d.primaries.at("SC-251")=="moon" &&
              d.primaries.at("SC-501")=="venus" && d.primaries.at("SC-751")=="mars","Burn regions");
        position(d.bodies.at(0),{4439305.2484478885,5605592.320895239,-2334257.1361511997});
    }

    if (level=="solar" || level=="stress" || level=="jupiter" || level=="neptune") {
        const auto& a=d.bodies.at(0);
        const auto& b=d.bodies.at(1);
        const auto radius=level=="jupiter"?69911000.:level=="neptune"?24622000.:6371000.;
        position(a,{radius+420000.,0.,0.});
        near(std::hypot(b.position_m[0]-a.position_m[0],b.position_m[1]),level=="stress"?200.:30.);
        near(a.radius_m,14.5);
        check(d.ships.at("SC-01").port_id=="A1","Missing docking metadata");
    }

    d.spec.contacts=true;
    World world(d.spec,d.bodies);
    const auto initial=world.state();
    if (level=="ferry") {
        const auto n=initial.rows.size();
        near(initial.centers_m.at(n-2)[2],1.);
        near(initial.centers_m.at(n-1)[2],1.);
        near(initial.inertia_kg_m2.at(n-2)[0],120000.);
        near(initial.inertia_kg_m2.at(n-1)[0],192000.);
        check(d.bodies[0].mass_stages.size()==1 && d.bodies[1].mass_stages.size()==2,"Incorrect ferry stages");
    }
    check(world.step_ticks().time_s==.05,"First scenario tick failed");
    check(world.events(0,"contact.begin").empty(),"Scenario starts in contact");
}

// Same roster, same integration epochs, same physical events with every
// number of execution lanes. Include a non-multiple of the AVX width.
void fleet_parity(const Scenes& scenes) {
    auto d=scenes.deploy("stress","ferry-twin");
    d.bodies.resize(389);
    d.spec.contacts=true;
    d.spec.window_s=500.;
    std::vector<Input> inputs;
    for (std::size_t i=0;i<d.bodies.size();++i) {
        const auto& b=d.bodies[i];
        Force f;
        f.body_id=b.id;
        f.vector={0.,350.+i,0.};
        f.frame=Frame::RTN;
        f.reference_body_id=d.primaries.at(b.id);
        f.mass_kg=Polynomial{b.inertial_mass_kg,-.2,0.};
        f.start_s=.25;
        f.duration_s=45.;
        inputs.emplace_back(f);
    }
    Force mixed;
    mixed.body_id=d.bodies.back().id;
    mixed.reference_body_id=d.bodies.front().id;
    mixed.start_s=48.;
    mixed.duration_s=1.;
    mixed.vector={100.,0.,0.};
    mixed.frame=Frame::VNB;
    inputs.emplace_back(mixed);
    inputs.emplace_back(Impulse{d.bodies.back().id,60.,{.1,0.,0.},{}});
    std::vector<State> reference;
    std::vector<Event> journal;
    for (auto lanes:{1u,2u,3u,4u,6u}) {
        d.spec.gravity_threads=lanes;
        check(gravity_info(d.spec,d.bodies.size()).threads==lanes,"Incorrect Rail worker count");
        World test(d.spec,d.bodies);
        test.schedule_many(inputs);
        std::size_t k=0;
        for (auto t:{.25,12.5,49.,1800.,3600.}) {
            test.advance_to(t);
            const auto s=test.state();
            if (lanes==1) reference.push_back(s);
            const auto& expected=reference[k++];
            check(s.time_s==t && s.rows==expected.rows && s.mass_kg==expected.mass_kg &&
                  s.orientations_xyzw==expected.orientations_xyzw &&
                  s.angular_velocity_rad_s==expected.angular_velocity_rad_s,
                  "Parallel Rail propagation diverged");
            if (t==12.5) test=World::fork(test.checkpoint());
        }
        auto events=test.events();
        if (lanes==1) journal=events;
        check(events.size()==journal.size() && test.events(0,"impulse").size()==1,"Changed event count");
        for (std::size_t i=0;i<events.size();++i) {
            const auto& a=events[i]; const auto& b=journal[i];
            check(a.sequence==b.sequence && a.bodies==b.bodies && a.time_s==b.time_s && a.kind==b.kind,
                  "Changed Rail event stream");
        }
    }
    // A real hit must survive the parallel separation proof, even when
    // almost all other pairs are distant. The separation proof must fall back.
    auto& a=d.bodies[0];
    auto& b=d.bodies[1];
    b.position_m=a.position_m;
    b.position_m[0]+=a.radius_m+b.radius_m+10.;
    b.velocity_m_s=a.velocity_m_s;
    b.velocity_m_s[0]-=2.;
    d.spec.gravity_threads=1;
    World oracle(d.spec,d.bodies);
    oracle.advance_to(20.);
    const auto hits=oracle.events(0,"contact.begin");
    check(!hits.empty(),"Expected a Jolt contact inside the long window");
    d.spec.gravity_threads=6;
    World parallel(d.spec,d.bodies);
    parallel.advance_to(20.);
    const auto actual=parallel.events(0,"contact.begin");
    check(actual.size()==hits.size() && actual.front().bodies==hits.front().bodies &&
          actual.front().time_s==hits.front().time_s,"Parallel sweep missed an impact");
}

void check_scenes(const std::filesystem::path& assets) {
    Scenes scenes(assets);
    const auto catalog=scenes.list();
    check(catalog.size()==12 && scenes.ships().size()>=4,"Unexpected scenario catalog");
    rejects([&]{ scenes.deploy("../solar"); });
    rejects([&]{ scenes.deploy("solar","../flight"); });
    for (const auto& entry:catalog) {
        const auto& id=entry.id;
        if (entry.contact_pair) {
            const auto d=scenes.deploy(id);
            check(d.rig && d.bodies.size()==2 && !entry.allow_ship_selection,"Invalid contact level");
            continue;
        }
        if (!entry.transfer.target.empty()) {
            if (!entry.available) {
                check(!entry.reason.empty(),"Missing optional Rail diagnostic");
                rejects([&]{ scenes.deploy(id); });
            } else {
                const auto mission=scenes.deploy(id);
                check(mission.ships.size()==static_cast<std::size_t>(entry.count) &&
                      mission.ships.count(mission.pilot) && mission.spec.rail_sha256.size()==64,"Invalid long Rail");
                World world(mission.spec,mission.bodies);
                check(world.step_ticks().time_s==.05,"Long Rail first step failed");
                std::cout<<"PASS "<<id<<" "<<mission.scene.coverage_s<<" s, "<<world.state().ids.size()<<" bodies\n";
            }
            continue;
        }
        check_deployment(scenes.deploy(id));
    }
    const auto base=scenes.deploy("solar");
    fleet_parity(scenes);
    const auto alt=scenes.deploy("solar","ferry-twin");
    check(alt.ships.at("SC-01").id=="ferry-twin" && alt.ships.at("SC-02").id=="flight",
          "Pilot selection affected a different ship");
    check(alt.bodies[0].mass_stages.size()==2 && alt.ships.at("SC-01").port_id.empty(),
          "Pilot override retained the old hardware");
    for (size_t i=0;i<base.bodies.size();++i)
        check(base.bodies[i].position_m==alt.bodies[i].position_m &&
              base.bodies[i].velocity_m_s==alt.bodies[i].velocity_m_s,"Ship swap changed orbits");
}
} // namespace

#ifdef _WIN32
int wmain(int argc,wchar_t** argv) {
#else
int main(int argc,char** argv) {
#endif
    try {
        check(argc==2,"Expected assets directory");
        check_scenes(argv[1]);
        std::cout<<"PASS scenario deployments, ship metadata, Rail catalog and Jolt first ticks\n";
    } catch (const std::exception& e) {
        std::cerr<<"Scenario test failed: "<<e.what()<<'\n';
        return 1;
    }
}
