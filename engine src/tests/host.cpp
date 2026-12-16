#include <orbit/host.hpp>
#include <algorithm>
#include <cmath>
#include <iostream>
#include <stdexcept>

using namespace orbit;
namespace {
using Files=std::vector<std::filesystem::path>;
#define CHECK(x) do { if (!(x)) throw std::runtime_error(#x); } while(false)
template<class Fn> void rejects(Fn fn) {
    try { fn(); } catch (const std::exception&) { return; }
    throw std::runtime_error("Invalid control was accepted");
}
void near(double a,double b,double tol=1.e-9) { CHECK(std::abs(a-b)<tol); }

BodySpec probe() {
    BodySpec body;
    body.id="ship";
    body.inertial_mass_kg=1000.;
    body.inertia_kg_m2=Tensor{1.,1.,1.,0.,0.,0.};
    return body;
}
void enable(Host& host,const std::string& name) {
    const auto h=host.handle("ship");
    if (name=="sunlight") host.command(name,"force",h,{0.,100.,0.});
    else if (name=="attitude")
        host.command(name,"hold",h,{0.,0.,std::sin(.25),std::cos(.25),2.,1.});
    else {
        const auto args=host.command(name,"preview",h,{1000.,0.,0.,1000./9.80665,900.,3.});
        CHECK(args.size()>=2);
        near(args[1],host.state().mass_kg.at(0)-3.);
        rejects([&]{host.command(name,"confirm",h,{args[0],0.});});
        host.command(name,"confirm",h,{args[0],1.});
        rejects([&]{host.command(name,"confirm",h,{args[0],1.});});
    }
}
void channels() {
    World w({}, {probe()});
    Force force;
    force.body_id="ship";
    force.duration_s=5.;
    force.channel={"environment","pressure"};
    force.vector={0.,100.,0.};
    auto second=force;
    second.channel.name="wind"; second.vector={100.,0.,0.};
    w.schedule_many({force,second});
    auto handle=w.handle("ship");
    auto other=World::fork(w.checkpoint());
    rejects([&]{other.cancel_channel_at(handle,force.channel,2.);});
    w.cancel_channel_at(handle,force.channel,2.);
    w.cancel_at("ship",3.); // direct inputs only
    w.advance_to(5.);
    const auto row=w.state().rows.front();
    near(row[3],.5);
    near(row[4],.2);
    auto end=w.events(0,"force.end");
    CHECK(end.size()==2 && end[0].time_s==2. && end[0].channel==force.channel);
    force.start_s=6.; force.mass_kg=Polynomial{1000.,-1.,0.};
    second.start_s=6.; second.mass_kg=force.mass_kg;
    rejects([&]{w.schedule_many({force,second});});
}
void combinations(const std::filesystem::path& root) {
    const std::vector<std::string> names{"attitude","propulsion","sunlight"};
    for (unsigned mask=0;mask<8;++mask) {
        Files files;
        for (int i=2;i>=0;--i) if (mask&(1u<<i)) files.push_back(root/names[i]);
        Host host;
        host.load(files);
        host.spawn_many({probe()});
        CHECK(host.mods().size()==files.size());
        for (const auto& name:host.mods()) enable(host,name);
        auto h=host.handle("ship");
        host.step_ticks(10);
        const auto s=host.state();
        near(s.mass_kg[0],mask&2 ? 999.5 : 1000.);
        CHECK((s.rows[0][3]>0.)==bool(mask&2));
        CHECK((s.rows[0][4]>0.)==bool(mask&4));
        CHECK((s.angular_velocity_rad_s[0][2]>0.)==bool(mask&1));
        for (const auto& name:host.mods()) {
            const auto result=host.command(name,"status",h);
            CHECK(result[0]==1 && result[1]==(name=="attitude"?10.:1.) && result[2]==10.);
        }
        if (mask!=7) continue;
        auto point=host.checkpoint();
        auto exact=Host::fork(point);
        rejects([&]{exact.command("sunlight","disable",h);});
        host.step_ticks(30);
        exact.step_ticks(30);
        const auto a=host.state(), b=exact.state();
        CHECK(a.rows==b.rows && a.mass_kg==b.mass_kg && a.orientations_xyzw==b.orientations_xyzw);
        near(a.mass_kg[0],998.);
        for (const auto& disabled:names) {
            auto branch=Host::fork(point);
            branch.disable(disabled);
            CHECK(branch.mods().size()==2);
            rejects([&]{branch.command(disabled,"status",branch.handle("ship"));});
            branch.step_ticks(30);
            const auto r=branch.state();
            near(r.mass_kg[0],disabled=="propulsion" ? 999.5 : 998.);
            if (disabled=="propulsion") near(r.rows[0][3],s.rows[0][3]);
            else near(r.rows[0][3],a.rows[0][3]);
            if (disabled=="sunlight") near(r.rows[0][4],s.rows[0][4]);
            else CHECK(r.rows[0][4]>s.rows[0][4]);
            if (disabled=="attitude") near(r.angular_velocity_rad_s[0][2],s.angular_velocity_rad_s[0][2]);
            else near(r.angular_velocity_rad_s[0][2],a.angular_velocity_rad_s[0][2]);
            auto revoke=branch.events(0,"input.revoked");
            // The 50 ms attitude segment already ended exactly at 0.5 s.
            // Both one-second forces are still active at that boundary.
            if (disabled=="attitude") CHECK(revoke.empty());
            else CHECK(revoke.size()==1 && revoke.front().channel.source==disabled);
        }
        host.disable("sunlight");
        host.disable("propulsion");
        host.disable("attitude");
        host.remove_many({h});
        host.step_ticks();
        CHECK(host.mods().empty() && host.state().rows.empty());
        auto middle=Host::fork(point);
        middle.advance_to(.525);
        const auto omega=middle.state().angular_velocity_rad_s[0];
        middle.disable("attitude");
        const auto revoked=middle.events(0,"input.revoked");
        CHECK(revoked.size()==1 && revoked[0].channel.source=="attitude");
        middle.advance_to(.75);
        near(middle.state().angular_velocity_rad_s[0][2],omega[2]);
        near(middle.state().mass_kg[0],999.25);
    }
}
void pressure(const std::filesystem::path& root) {
    BodySpec sun;
    sun.id="sun";
    auto ship=probe();
    ship.position_m[0]=2.*149597870700.;
    Host host({}, {ship,sun});
    host.load({root/"sunlight"});
    auto h=host.handle("ship");
    host.command("sunlight","enable",h,{4.,2.});
    host.step_ticks(20);
    near(host.state().rows[0][3],.002);
    host.remove_many({host.handle("sun")});
    const auto before=host.command("sunlight","status",h);
    rejects([&]{host.step_ticks();});
    CHECK(host.time_s()==1. && host.command("sunlight","status",h)==before);
    host.disable("sunlight");
    host.step_ticks();
    near(host.time_s(),1.05);
}
void rollback(const std::filesystem::path& root) {
    WorldSpec spec;
    spec.contacts=true; spec.jolt_executable="/proc/self/exe";
    auto ship=probe(); ship.radius_m=1.;
    auto b=ship; b.id="second"; b.position_m[0]=20.;
    Host host(spec,{ship,b});
    host.load({root/"propulsion",root/"attitude",root/"sunlight"});
    for (const auto& name:host.mods()) enable(host,name);
    const auto state=host.state();
    rejects([&]{host.step_ticks();});
    CHECK(host.time_s()==0. && host.events().empty() && host.state().mass_kg==state.mass_kg);
    CHECK(host.state().orientations_xyzw==state.orientations_xyzw);
    for (const auto& name:host.mods())
        CHECK(host.command(name,"status",host.handle("ship"))==std::vector<double>({1.,0.,0.}));
}

void authorization(const std::filesystem::path& root) {
    Host host;
    host.load({root/"propulsion"});
    const auto h=host.spawn_many({probe()}).front();
    const auto preview=host.command("propulsion","preview",h,{1000.,0.,0.,1000./9.80665,900.,2.});
    auto trial=Host::fork(host.checkpoint());
    rejects([&]{trial.command("propulsion","confirm",trial.handle("ship"),{preview[0],1.});});
    host.command("propulsion","confirm",h,{preview[0],1.});
    host.step_ticks(1);
    near(host.state().mass_kg[0],999.95);
    trial.step_ticks(1);
    near(trial.state().mass_kg[0],1000.);
    auto branch=Host::fork(host.checkpoint());
    branch.disable("propulsion");
    branch.step_ticks(2);
    near(branch.state().mass_kg[0],999.95);
    host.step_ticks(2);
    near(host.state().mass_kg[0],999.85);
    auto massive=probe();
    massive.id="primary";
    massive.gravity_mass_kg=1000.;
    auto source=host.spawn_many({massive}).front();
    rejects([&]{host.command("propulsion","preview",source,{1000.,0.,0.,300.,900.,2.});});
}

void passive_coast(const std::filesystem::path& root) {
    Host h({}, {probe()});
    h.load({root/"sunlight"});
    CHECK(h.passive() && Host::fork_forecast(h.checkpoint()).mods().empty());
    enable(h,"sunlight");
    h.step_ticks();
    h.command("sunlight","disable",h.handle("ship"));
    CHECK(!h.passive()); // the last control window still owns a force
    auto trial=Host::fork_forecast(h.checkpoint());
    CHECK(trial.mods().size()==1);
    trial.advance_to(1.);
    h.coast_to(1.);
    CHECK(h.passive());
    near(h.state().rows.at(0)[4],.005);
    near(trial.state().rows.at(0)[4],.005);
    Force a;
    a.body_id="ship"; a.start_s=2.; a.duration_s=1.; a.vector={1.,0.,0.};
    auto b=a;
    b.body_id="missing";
    const auto before=h.revision();
    rejects([&]{h.schedule_many({"sunlight","fake"},{a});});
    rejects([&]{h.schedule_many({"app","x"},{a,b});});
    CHECK(h.revision()==before);
    h.coast_to(5.);
    near(h.state().rows[0][3],0.);
    enable(h,"sunlight");
    h.step_ticks();
    near(h.state().rows[0][4],.010);
}
void rated_control(const std::filesystem::path& root) {
    Host host({}, {probe()});
    host.load({root/"attitude"});
    const auto h=host.handle("ship");
    const Vec3 torque{.5,.5,.5}, speed{.04,.04,.04};
    rejects([&]{host.set_rotation_limits(h,{torque,speed,-.1});});
    host.set_rotation_limits(h,{torque,speed,.075});
    host.command("attitude","hold",h,{0.,0.,1.,0.});
    host.step_ticks();
    CHECK(host.events(0,"torque.begin").empty());
    auto fork=Host::fork(host.checkpoint());
    rejects([&]{fork.set_rotation_limits(h,{torque,speed,0.});});
    for (auto* w:{&host,&fork}) {
        w->step_ticks();
        near(w->events(0,"torque.begin").at(0).time_s,.075);
        near(w->state().angular_velocity_rad_s[0][2],.025*.15*std::acos(-1.));
        w->step_ticks(10);
        near(w->state().angular_velocity_rad_s[0][2],.04);
        // Manual gains cannot bypass the physical ratings.
        w->command("attitude","hold",w->handle("ship"),{0.,0.,0.,1.,1.e6,1.e6});
        w->step_ticks();
        near(w->state().angular_velocity_rad_s[0][2],.015);
    }
    CHECK(host.state().orientations_xyzw==fork.state().orientations_xyzw);
    host.command("attitude","stop",h);
    host.step_ticks();
    host.remove_many({h});
    const auto replacement=host.spawn_many({probe()}).at(0);
    host.command("attitude","hold",replacement,{0.,0.,1.,0.,1.,0.});
    host.step_ticks();
    near(host.state().angular_velocity_rad_s[0][2],.05*std::acos(-1.));
}

void event_history(const std::filesystem::path& root) {
    Host host;
    host.load({root/"sunlight"});
    host.spawn_many({probe()});
    const auto first=host.events().at(0);
    host.discard_events_through(first.sequence);
    // The pending creation must survive until the mod receives its first batch.
    CHECK(host.events().size()==1);
    enable(host,"sunlight");
    const auto cursor=host.step_ticks().last_sequence;
    CHECK(cursor==2);
    host.discard_events_through(cursor);
    CHECK(host.events(cursor).empty());
    rejects([&]{host.events(0);});
    host.disable("sunlight");
    CHECK(host.events(cursor).at(0).sequence==cursor+1);
    host.discard_events_through(cursor+1);
    host.remove_many({host.handle("ship")});
    CHECK(host.events(cursor+1).at(0).sequence==cursor+2);
}
} // namespace

int main(int argc,char** argv) {
    if (argc==2 && std::string(argv[1])=="--flight-frames") {
        std::cout.write("TOG_FLT1",8).flush();
        char header[12];
        std::cin.read(header,sizeof(header));
        return 0;
    }
    CHECK(argc==2);
    channels();
    combinations(argv[1]);
    pressure(argv[1]);
    rollback(argv[1]);
    authorization(argv[1]);
    rated_control(argv[1]);
    passive_coast(argv[1]);
    event_history(argv[1]);
}
