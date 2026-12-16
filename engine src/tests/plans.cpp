#include "../mods/orbit_game/backend/plans.hpp"
#include "../mods/orbit_game/backend/scenes.hpp"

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

void meeting_avoidance() {
    auto target=ship("target");
    target.position_m={30.,0.,0.};
    auto obstacle=ship("other");
    obstacle.position_m={12.,.5,0.};
    Host h(contacts(),{ship(),target,obstacle});
    const auto c=craft(h);
    Planner p;
    Meeting m;
    const auto preview=[&]{return p.rendezvous(h,c,h.handle("target"),2.,20.,m);};
    auto surfaces=preview();
    CHECK(surfaces.avoidance==Avoidance::Surfaces && surfaces.clearance_m>0.);
    m.avoidance=Avoidance::All;
    rejects([&]{preview();});
    rejects([&]{p.confirm(h,c,surfaces.token,true);});
    m.avoidance=Avoidance::Off;
    CHECK(preview().avoidance==Avoidance::Off && h.time_s()==0. && h.events().empty());
    m.avoidance=Avoidance::Surfaces;
    surfaces=preview();
    p.confirm(h,c,surfaces.token,true);
    h.advance_to(surfaces.end_s);
    CHECK(h.contacts_enabled() && !h.events(0,"contact.begin").empty());

    // Same obstacle placed last in the roster, now a gravitating body.
    // Even when no spacecraft pairs are checked the surface still blocks.
    obstacle.gravity_mass_kg=1.;
    Host massive(contacts(),{ship(),target,obstacle});
    const auto pilot=craft(massive);
    rejects([&]{p.rendezvous(massive,pilot,massive.handle("target"),2.,20.,m);});
    m.avoidance=Avoidance::Off;
    CHECK(p.rendezvous(massive,pilot,massive.handle("target"),2.,20.,m).clearance_m>0.);
    CHECK(massive.time_s()==0. && massive.events().empty());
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

void meeting_window() {
    auto target=ship("target");
    target.position_m={30.,0.,0.};
    Host h(contacts(),{ship(),target});
    Planner p;
    auto c=craft(h);
    RendezvousTask task{{},"target",2.,30.};
    auto& m=task.settings;
    m.departure_s=.25;
    m.min_flight_s=2.;
    m.wait_s=10.;
    m.window_only=true;
    m.max_dv_m_s=6.;
    const auto wait=[&](const std::string& id) {
        auto until=std::chrono::steady_clock::now()+std::chrono::seconds(10);
        SearchStatus result;
        do {
            std::this_thread::sleep_for(std::chrono::milliseconds(2));
            result=p.poll_search(h,id,false);
        } while (!result.done && std::chrono::steady_clock::now()<until);
        CHECK(result.done && result.error.empty());
        return result;
    };
    auto id=p.start_search(h,c,task);
    auto status=wait(id);
    CHECK(status.window && status.choices.empty() && !p.status(h,c).active);
    auto& w=*status.window;
    CHECK(w.rows_done==17 && w.cells.size()==17*17 && w.departures.size()==17);
    CHECK(w.cells.front().status=="budget" && w.cells[16].status=="order");
    rejects([&]{p.select(h,id,0);});
    rejects([&]{p.review_cell(h,id,16);});
    rejects([&]{p.review_cell(h,id,0);});
    rejects([&]{p.review_cell(h,id,w.cells.size());});
    for (const auto i:w.picks) CHECK(i>=0 && w.cells.at(i).status=="estimate");
    for (const auto& cell:w.cells) if (cell.status=="estimate") {
        CHECK(cell.dv<=6. && cell.dv>=w.cells[w.picks[0]].dv);
        CHECK(cell.arrival>=w.cells[w.picks[1]].arrival);
        CHECK(cell.arrival-cell.departure>=w.cells[w.picks[2]].arrival-w.cells[w.picks[2]].departure-1.e-9);
        near(cell.dv,52./(cell.arrival-cell.departure),1.e-6);
    }
    std::string previous;
    for (const auto i:{w.picks[0],w.picks[1]}) {
        auto review=p.review_cell(h,id,i);
        CHECK(wait(review).choices.size()==1);
        const auto choice=p.select(h,review,0);
        near(choice.nodes.front().at_s,w.cells[i].departure);
        near(choice.end_s,w.cells[i].arrival);
        CHECK(choice.delta_v_m_s<=6. && choice.clearance_m>0.);
        if (!previous.empty()) rejects([&]{p.confirm(h,c,previous,true);});
        previous=choice.token;
    }
    CHECK(h.time_s()==0. && h.events().empty());
    m.max_dv_m_s=0.;
    m.wait_s=0.;
    m.search.density=2;
    auto locked=p.start_search(h,c,task);
    const auto blocked=wait(locked);
    CHECK(blocked.window && blocked.window->departures.size()==1 &&
          blocked.window->cells.size()==21 && blocked.window->picks[0]<0);
    rejects([&]{p.confirm(h,c,previous,true);});
    rejects([&]{p.review_cell(h,id,0);});
    h.step_ticks();
    rejects([&]{p.review_cell(h,locked,0);});
}

void parallel_journey(const std::filesystem::path& assets) {
    // The shipped day-long Rail keeps this regression independent of private
    // ephemerides. Use one fast lunar flyby from a single parking orbit.
    FlightSettings settings;
    settings.levels["journey"].file=std::filesystem::absolute(assets/"levels"/"flight-day1.trk");
    auto scene=Scenes(assets).deploy("journey","",settings);
    scene.spec.contacts=true;
    scene.spec.window_s=3600.;
    Host host(scene.spec,scene.bodies);
    // A descending test particle crosses the Rail Earth surface. A branch
    // restricted to the Moon must leave the body's gravity and trajectory intact.
    auto descending=scene.bodies.front();
    descending.position_m={6371010.,0.,0.};
    descending.velocity_m_s={-100.,0.,0.};
    Host crossing(scene.spec,{descending});
    const auto checkpoint=crossing.checkpoint();
    auto earth=Host::fork_forecast(checkpoint,{descending.id,{"earth"}});
    auto moon=Host::fork_forecast(checkpoint,{descending.id,{"moon"}});
    auto off=Host::fork_forecast(checkpoint,{});
    rejects([&]{Host::fork_forecast(checkpoint,{descending.id,{"absent"}});});
    rejects([&]{Host::fork_forecast(checkpoint,{descending.id,{descending.id}});});
    for (auto* world:{&earth,&moon,&off}) world->advance_to(1.);
    CHECK(earth.events(0,"contact.begin").size()==1 && moon.events().empty() && off.events().empty());
    CHECK(!off.contacts_enabled() && crossing.contacts_enabled() && crossing.time_s()==0.);
    CHECK(earth.state().rows==moon.state().rows && earth.state().rows==off.state().rows);
    const auto& ship=scene.ships.at(scene.pilot);
    Craft c{host.handle(scene.pilot),"earth",ship.dry_kg,ship.isp_s,ship.thrust_n};
    Planner planner;
    const auto before=host.state();
    Journey j;
    j.target="moon";
    j.altitude_m=100000.;
    j.departure_s=1.;
    j.flight_s=65000.;
    j.coverage_s=86400.;
    j.background=scene.spec;
    j.capture=false;
    j.search.results=2;
    auto run=[&](std::size_t threads,bool stop){
        j.search.workers=threads;
        j.search.continuous=stop;
        const auto id=planner.start_search(host,c,j);
        SearchStatus s;
        const auto until=std::chrono::steady_clock::now()+std::chrono::seconds(30);
        do {
            std::this_thread::sleep_for(std::chrono::milliseconds(2));
            s=planner.poll_search(host,id,stop && s.reviewed>0);
        } while (!s.done && std::chrono::steady_clock::now()<until);
        if (!s.error.empty()) throw std::runtime_error(s.error);
        CHECK(s.done && s.stopped==stop && !s.timed_out && !s.choices.empty());
        CHECK(s.workers==orbit_planner::search_workers(threads));
        CHECK(!stop ? s.choices.size()==2 : s.choices.size()<=2);
        CHECK(s.attempted>=s.reviewed && host.state().rows==before.rows && host.events().empty());
        std::vector<Proposal> proposals;
        for (size_t k=0;k<s.choices.size();++k) proposals.push_back(planner.select(host,id,k));
        CHECK(!planner.status(host,c).active);
        return proposals;
    };
    const auto serial=run(1,false);
    const auto parallel=run(4,false);
    for (size_t i=0;i<serial.size();++i) {
        const auto& a=serial[i];
        const auto& b=parallel[i];
        CHECK(a.end_s==b.end_s && a.delta_v_m_s==b.delta_v_m_s && a.remaining_kg==b.remaining_kg);
        CHECK(a.nodes.size()==b.nodes.size() && a.miss_m==b.miss_m && b.miss_m<=500.);
        for (size_t k=0;k<a.nodes.size();++k)
            CHECK(a.nodes[k].at_s==b.nodes[k].at_s && a.nodes[k].vector==b.nodes[k].vector);
    }
    const auto stopped=run(3,true);
    rejects([&]{planner.confirm(host,c,parallel.back().token,true);});
    rejects([&]{planner.confirm(host,c,stopped.back().token,false);});
    j.search.budget_s=1.e-9;
    const auto id=planner.start_search(host,c,j);
    SearchStatus timed;
    const auto until=std::chrono::steady_clock::now()+std::chrono::seconds(5);
    do {
        std::this_thread::sleep_for(std::chrono::milliseconds(2));
        timed=planner.poll_search(host,id,false);
    } while (!timed.done && std::chrono::steady_clock::now()<until);
    CHECK(timed.done && timed.timed_out && timed.choices.empty() && host.time_s()==0.);
    rejects([&]{planner.select(host,id,0);});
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

int main(int argc,char** argv) {
    try {
        authorization();
        manual();
        revisions();
        contact_rejection();
        meeting_avoidance();
        transfer();
        rendezvous();
        search_authorization();
        meeting_window();
        CHECK(argc==2);
        parallel_journey(argv[1]);
        fitting();
    } catch (const std::exception& error) {
        std::cerr << "Flight plan checks failed: " << error.what() << '\n';
        return 1;
    }
}
