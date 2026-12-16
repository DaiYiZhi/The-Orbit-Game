#include "../mods/orbit_game/backend/plans.hpp"

#include <cmath>
#include <iostream>
#include <stdexcept>
#include <thread>
#include <chrono>

namespace {
using namespace orbit;
using namespace orbit_game;
#define CHECK(x) do { if (!(x)) throw std::runtime_error(#x); } while (false)

void near(double actual, double expected, double epsilon=1.e-8) {
    if (!(std::abs(actual-expected)<=epsilon))
        throw std::runtime_error("Expected "+std::to_string(expected)+", got "+std::to_string(actual));
}

template<class F> void rejects(F fn) {
    try { fn(); }
    catch (const std::invalid_argument&) { return; }
    throw std::runtime_error("Invalid maneuver was accepted");
}

BodySpec ship(std::string id="ship") {
    BodySpec result;
    result.id=std::move(id);
    result.radius_m=1.;
    result.inertial_mass_kg=1000.;
    return result;
}

WorldSpec contacts() {
    WorldSpec spec;
    spec.contacts=true;
    return spec;
}

Craft craft(const Host& world, const std::string& ref={}) {
    return {world.handle("ship"),ref,900.,1000./9.80665,1000.};
}

void authorization() {
    Planner p;
    const std::vector<Node> nodes{{"node",.25,0.,{1.,0.,0.}}};
    Host no_jolt({}, {ship()});
    rejects([&] { p.manual(no_jolt,craft(no_jolt),nodes,.1,1.); });
    Host h(contacts(), {ship()});
    const auto c=craft(h);
    auto draft=p.manual(h,c,nodes,.1,1.);
    CHECK(draft.token.size()==64 && draft.revision==1);
    rejects([&] { p.confirm(h,c,draft.token,false); });
    rejects([&] { p.confirm(h,c,"forged",true); });
    auto branch=Host::fork(h.checkpoint());
    rejects([&] { p.confirm(branch,craft(branch),draft.token,true); });
    h.spawn_many({[] { auto b=ship("far"); b.position_m[1]=100.; return b; }()});
    rejects([&] { p.confirm(h,c,draft.token,true); });
    draft=p.manual(h,c,nodes,.1,1.);
    h.step_ticks();
    rejects([&] { p.confirm(h,c,draft.token,true); });
    draft=p.manual(h,c,nodes,.15,1.);
    h.remove_many({c.body});
    h.spawn_many({ship()});
    rejects([&] { p.confirm(h,craft(h),draft.token,true); });
    rejects([&] { p.manual(h,c,nodes,.15,1.); });
    CHECK(!p.status(h,craft(h)).active);
    CHECK(h.events(0,"impulse").empty());
    const auto fresh=craft(h);
    rejects([&] { p.manual(h,fresh,{{"bad",.2,.5,{1001.,0.,0.}}},.15,1.); });
    rejects([&] { p.manual(h,fresh,{{"bad",.2,0.,{10000.,0.,0.}}},.15,1.); });
    rejects([&] { p.manual(h,fresh,{nodes[0],nodes[0]},.15,1.); });
    rejects([&] { p.manual(h,fresh,nodes,.09,1.); });
}

void manual() {
    Planner planner;
    Host world(contacts(),{ship()});
    const auto c=craft(world);
    const auto before=world.state();
    const std::vector<Node> nodes{
        {"brake",3.,0.,{-1.,0.,0.}},
        {"depart",.1,0.,{1.,0.,0.}},
        {"sustain",.3,2.,{1000.,0.,0.}}
    };
    auto preview=planner.manual(world,c,nodes,.1,4.);
    const auto mass_after_kick=1000.*std::exp(-.001);
    const auto final_mass=(mass_after_kick-2.)*std::exp(-.001);
    near(preview.remaining_kg,final_mass-900.);
    near(preview.fuel_kg,1000.-final_mass);
    near(preview.samples.back().baseline[0],0.);
    CHECK(preview.samples.back().state[0]>0.);
    CHECK(world.state().rows==before.rows && world.state().mass_kg==before.mass_kg);
    CHECK(world.time_s()==0. && world.events().empty() && world.revision()==before.revision);
    // Returned vectors are caller-owned. Altering them cannot affect the seal.
    preview.nodes[0].vector[0]=900.;
    const auto accepted=planner.confirm(world,c,preview.token,true);
    CHECK(accepted.active && accepted.nodes[0].id=="depart" && accepted.nodes[0].vector[0]==1.);
    rejects([&] { planner.confirm(world,c,preview.token,true); });
    const auto expected=forecast(world,c,4.,8);
    CHECK(expected.size()==9 && world.events().empty());
    for (int i=0; i<6; ++i) near(expected.back().state[i],preview.samples.back().state[i]);
    world.advance_to(4.);
    const auto state=world.state();
    near(state.mass_kg[0],final_mass);
    for (int i=0; i<6; ++i) near(state.rows[0][i],preview.samples.back().state[i]);
    const auto status=planner.status(world,c);
    CHECK(!status.active && status.plan_id==preview.plan_id);
    near(status.consumed_kg,1000.-final_mass);
    const auto kicks=world.events(0,"impulse");
    CHECK(kicks.size()==2 && kicks[0].channel.source=="orbit_game");
    rejects([&] { planner.abort(world,c,4.1); });
}

void revisions() {
    Planner planner;
    Host h(contacts(),{ship()});
    const auto c=craft(h);
    auto draft=planner.manual(h,c,{{"drive",.1,4.,{1000.,0.,0.}},{"future",5.,0.,{0.,10.,0.}}},.1,6.);
    const auto first=planner.confirm(h,c,draft.token,true);
    h.advance_to(1.);
    near(h.state().mass_kg[0],999.1);
    rejects([&] { planner.manual(h,c,{{"drive",2.,0.,{0.,2.,0.}}},1.5,6.); });
    draft=planner.manual(h,c,{{"future",2.,0.,{0.,2.,0.}}},1.5,5.);
    near(draft.remaining_kg,998.6*std::exp(-.002)-900.);
    const auto second=planner.confirm(h,c,draft.token,true);
    CHECK(second.plan_id==first.plan_id && second.revision==2 && second.nodes.size()==2);
    CHECK(second.nodes[0].id=="drive" && second.nodes[1].id=="future");
    near(second.nodes[0].duration_s,1.4);
    near(h.state().mass_kg[0],999.1);
    h.advance_to(1.25);
    near(h.state().mass_kg[0],998.85);
    // Abort exactly at the pending impulse. Preserve only the left-hand mass.
    const auto cancel=planner.abort(h,c,2.);
    near(cancel.remaining_kg,98.6);
    rejects([&] { planner.confirm(h,c,cancel.token,false); });
    const auto third=planner.confirm(h,c,cancel.token,true);
    CHECK(third.revision==3 && third.nodes.size()==1 && third.active);
    h.advance_to(6.);
    near(h.state().mass_kg[0],998.6);
    near(h.state().rows[0][4],0.);
    CHECK(h.events(0,"impulse").empty());
    CHECK(h.events(0,"force.begin").size()==1 && h.events(0,"force.end").size()==1);
    near(h.events(0,"force.end").front().time_s,1.5);
}

void contact_rejection() {
    auto obstacle=ship("other");
    obstacle.position_m[0]=10.;
    Host h(contacts(),{ship(),obstacle});
    Planner p;
    const auto c=craft(h);
    const auto safe=p.manual(h,c,{{"out",.1,0.,{0.,1.,0.}}},.1,1.);
    rejects([&] { p.manual(h,c,{{"out",.1,0.,{10.,0.,0.}}},.1,2.); });
    rejects([&] { p.confirm(h,c,safe.token,true); });
    CHECK(h.events().empty() && h.time_s()==0.);
    near(h.state().mass_kg[0],1000.);
}

void transfer() {
    auto planet=ship("planet");
    planet.inertial_mass_kg=planet.gravity_mass_kg=1.e5/6.67430e-11;
    planet.radius_m=500.;
    auto pilot=ship();
    pilot.position_m={1000.,0.,0.};
    pilot.velocity_m_s={0.,10.,0.};
    Host h(contacts(),{planet,pilot});
    Planner p;
    const auto c=craft(h,"planet");
    const auto plan=p.transfer(h,c,700.,1.);
    const double expected_t=1.+std::acos(-1.)*std::sqrt(1100.*1100.*1100./1.e5);
    near(plan.end_s,expected_t);
    CHECK(plan.nodes.size()==2 && plan.miss_m<1.e-5 && plan.relative_speed_m_s<1.e-5);
    CHECK(plan.nodes[0].id!=plan.nodes[1].id && plan.fuel_kg>0.);
    CHECK(h.events().empty() && h.time_s()==0.);
    p.confirm(h,c,plan.token,true);
    h.advance_to(plan.end_s);
    const auto row=h.state().rows[1];
    near(std::hypot(row[0],row[1]),1200.,1.e-5);
    near(std::hypot(row[3],row[4]),std::sqrt(1.e5/1200.),1.e-6);
    near(h.state().mass_kg[1],plan.remaining_kg+900.);
}

void rendezvous() {
    auto target=ship("target");
    target.position_m={30.,0.,0.};
    target.velocity_m_s={0.,1.,0.};
    Host h(contacts(),{ship(),target});
    Planner p;
    const auto c=craft(h);
    const auto draft=p.rendezvous(h,c,h.handle("target"),2.,20.);
    CHECK(draft.nodes.size()==2 && draft.miss_m<1.e-6 && draft.relative_speed_m_s<1.e-6);
    p.confirm(h,c,draft.token,true);
    h.advance_to(draft.end_s);
    const auto s=h.state();
    near(std::hypot(s.rows[1][0]-s.rows[0][0],s.rows[1][1]-s.rows[0][1]),4.,1.e-6);
    near(s.rows[0][4],1.);
    CHECK(h.events(0,"contact.begin").empty());
}

void search_authorization() {
    auto target=ship("target");
    target.position_m={30.,0.,0.};
    Host h(contacts(),{ship(),target});
    const auto c=craft(h);
    Planner p;
    RendezvousTask task{{},"target",2.,30.};
    task.settings.min_flight_s=15.;
    task.settings.search.results=2;
    const auto id=p.start_search(h,c,task);
    const auto until=std::chrono::steady_clock::now()+std::chrono::seconds(30);
    SearchStatus status;
    do {
        std::this_thread::sleep_for(std::chrono::milliseconds(3));
        status=p.poll_search(h,id,false);
    } while (!status.done && std::chrono::steady_clock::now()<until);
    CHECK(status.done && status.choices.size()==2 && status.choices[0].dv<=status.choices[1].dv);
    CHECK(!p.status(h,c).active && h.time_s()==0. && h.events().empty());
    const auto first=p.select(h,id,0);
    const auto second=p.select(h,id,1);
    rejects([&]{p.confirm(h,c,first.token,true);});
    rejects([&]{p.confirm(h,c,second.token,false);});
    p.confirm(h,c,second.token,true);
    rejects([&]{p.select(h,id,0);});
    CHECK(p.status(h,c).active && h.time_s()==0.);
    const auto stale=p.start_search(h,c,task);
    h.step_ticks();
    rejects([&]{p.poll_search(h,stale,false);});
    rejects([&]{p.select(h,stale,0);});
}

void fitting() {
    Host h(contacts(),{ship()});
    const auto c=craft(h);
    Planner p;
    const auto single=p.fit(h,c,{{"free",4.,0.,{2.,0.,0.}}},1.,20.);
    CHECK(single.nodes.size()==1 && single.nodes[0].id=="free" && single.nodes[0].duration_s>0.);
    near(single.nodes[0].duration_s,1000.*(-std::expm1(-.002)));
    near(single.samples.back().state[0],32.,1.e-7);
    near(single.samples.back().state[3],2.,1.e-8);
    near(single.samples.back().ideal[0],32.);
    near(single.samples.back().baseline[0],0.);
    CHECK(h.time_s()==0. && h.events().empty());
    rejects([&]{p.fit(h,c,{{"overdraw",10.,0.,{200.,0.,0.}}},1.,400.);});
    rejects([&]{p.confirm(h,c,single.token,true);});
    rejects([&]{p.fit(h,c,{{"one",3.,0.,{2.,0.,0.}},{"two",3.1,0.,{2.,0.,0.}}},1.,15.);});
    rejects([&]{p.fit(h,c,{{"burn",1.,.2,{1.,0.,0.}}},1.,15.);});
    rejects([&]{p.fit(h,c,{{"short",1.,0.,{10.,0.,0.}}},1.,2.);});
    // Both endpoints are clipped. Simply replacing kicks by rated burns
    // would miss by roughly one metre. The two-burn correction is required.
    const auto pair=p.fit(h,c,{{"first",1.,0.,{1.,0.,0.}},{"last",20.,0.,{-1.,0.,0.}}},1.,20.);
    CHECK(pair.nodes.size()==2 && pair.nodes[0].id=="first" && pair.nodes[1].id=="last");
    CHECK(pair.nodes[0].at_s>=1. && pair.nodes[1].at_s+pair.nodes[1].duration_s<=20.);
    for (const auto& node : pair.nodes) {
        CHECK(node.duration_s>0.);
        CHECK(std::hypot(node.vector[0],node.vector[1],node.vector[2])<=c.max_thrust_n);
    }
    CHECK(pair.miss_m<=.05 && pair.relative_speed_m_s<=.001);
    near(pair.samples.back().ideal[0],19.);
    near(pair.samples.back().ideal[3],0.);
    near(h.state().mass_kg[0],1000.);
    p.confirm(h,c,pair.token,true);
    h.advance_to(20.);
    const auto final=h.state();
    near(final.rows[0][0],19.,.05);
    near(final.rows[0][3],0.,.001);
    near(final.mass_kg[0],pair.remaining_kg+900.);
    CHECK(h.events(0,"impulse").empty() && h.events(0,"force.begin").size()==2 &&
          h.events(0,"force.end").size()==2);
}
} // namespace

int main() {
    try {
        authorization();
        manual();
        revisions();
        contact_rejection();
        transfer();
        rendezvous();
        search_authorization();
        fitting();
    } catch (const std::exception& error) {
        std::cerr << "Flight plan checks failed: " << error.what() << '\n';
        return 1;
    }
}
