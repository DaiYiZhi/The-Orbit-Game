#include <orbit/engine.hpp>
#include <cmath>
#include <cstring>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <unistd.h>

using namespace orbit;
namespace {
#define CHECK(x) do { if (!(x)) throw std::runtime_error(#x); } while (false)
template<class Fn> void rejects(Fn fn) {
    try { fn(); } catch (const std::exception&) { return; }
    throw std::runtime_error("Invalid operation accepted");
}
void near(double x,double y,double eps=1e-9) { CHECK(std::abs(x-y)<eps); }
BodySpec ball(std::string id,double x,double vx) {
    BodySpec b;
    b.id=std::move(id); b.radius_m=.5; b.position_m[0]=x; b.velocity_m_s[0]=vx;
    return b;
}

void lifecycle() {
    WorldSpec spec;
    spec.contacts=true;
    World w(spec);
    CHECK(w.state().rows.empty());
    w.advance_to(1.);
    CHECK(World::fork(w.checkpoint()).time_s()==1.);
    auto h=w.spawn_many({ball("a",-2.,1.),ball("b",2.,-1.)});
    auto rev=w.revision();
    rejects([&]{ w.spawn_many({ball("new",0,0),ball("a",1,0)}); });
    CHECK(w.revision()==rev && w.state().ids.size()==2);
    auto trial=World::fork(w.checkpoint());
    rejects([&]{ trial.remove_many({h[0]}); });
    trial.advance_to(2.75);
    auto hits=trial.events(0,"contact.begin");
    CHECK(hits.size()==1 && hits.front().bodies.at(0)=="a");
    near(hits.front().time_s,2.5,1e-6);
    auto overlap=World::fork(trial.checkpoint());
    overlap.advance_to(2.9);
    CHECK(overlap.events().empty());
    trial.advance_to(5.);
    CHECK(trial.events().size()==1);
    CHECK(w.time_s()==1. && w.events(0,"contact.begin").empty());
    w.advance_to(1.05);
    const auto sample=w.sample({1.03,1.02,1.05});
    near(sample[1][0][0],-1.98);
    rejects([&]{ w.sample({1.06}); });
    auto more=w.spawn_many({ball("c",7,0)});
    w.remove_many({h[1]});
    CHECK(w.state().ids.at(1)=="c");
    auto fresh=w.spawn_many({ball("b",99,0)}).front();
    CHECK(h[1].generation!=fresh.generation);
    rejects([&]{ w.remove_many({more[0],h[1]}); });
    CHECK(w.state().ids.size()==3);
    w.remove_many({fresh,h[0],more[0]});
    CHECK(w.advance_to(3.).time_s==3. && w.state().rows.empty());
    CHECK(w.events(0,"body.removed").size()==4);
}

void programs() {
    auto body=ball("a",0.,0.);
    body.inertial_mass_kg=1000;
    World w({}, {body});
    Force f;
    f.body_id="a"; f.duration_s=100.; f.vector={1000.,0.,0.};
    f.mass_kg=Polynomial{1000.,-1.,0.};
    Force bad=f;
    bad.mass_kg=Polynomial{1000.,-60.,.6}; // endpoints valid, interior negative
    rejects([&]{w.schedule_many({bad});});
    rejects([&]{w.schedule_many({f,f});});
    CHECK(w.events().empty());
    w.schedule_many({f});
    rejects([&]{w.remove_many({w.handle("a")});});
    w.advance_to(25.);
    auto branch=World::fork(w.checkpoint());
    auto other=World::fork(w.checkpoint());
    other.cancel_at("a",50.);
    rejects([&]{other.cancel_at("a",25.);});
    other.advance_to(100.);
    near(other.state().mass_kg[0],950.);
    near(other.state().rows[0][3],1000.*std::log(1000./950.));
    w.advance_to(100.);
    branch.advance_to(100.);
    CHECK(w.state().rows==branch.state().rows);
    near(w.state().rows[0][3],1000.*std::log(1000./900.));
    near(w.state().mass_kg[0],900.);
    CHECK(w.events(0,"force.end").size()==1);
    Force accel=f;
    accel.start_s=100.; accel.duration_s=2.; accel.mass_kg.reset();
    accel.vector={0.,2.,0.}; accel.rate={0.,1.,0.}; accel.acceleration=true;
    w.schedule_many({accel,Impulse{"a",102.,{0.,3.,0.},899.}});
    w.advance_to(102.);
    near(w.state().rows[0][4],9.);
    near(w.sample({102.})[0][0][4],6.); // accepted trajectory has the left limit
    near(w.state().mass_kg[0],899.);
    CHECK(w.events(0,"impulse").size()==1);
    auto snap=w.state(); snap.rows[0][0]=99999.;
    CHECK(w.state().rows[0][0]!=99999.);
    rejects([&]{w.advance_to(std::numeric_limits<double>::infinity());});
    rejects([&]{w.advance_to(101.);});
}

void rollback() {
    // This client greets the host but never finishes the first transaction.
    WorldSpec spec;
    spec.jolt_executable="/proc/self/exe";
    spec.contacts=true;
    World w(spec,{ball("a",0,1),ball("b",4,-1)});
    w.schedule_many({Impulse{"a",.05,{.2,0,0},.5}});
    const auto before=w.state();
    rejects([&]{w.step_ticks();});
    CHECK(w.time_s()==0. && w.events().empty());
    CHECK(w.state().rows==before.rows && w.state().mass_kg==before.mass_kg);
    World broken({}, {ball("a",0,0),ball("b",3,0)});
    Force rtn;
    rtn.body_id="a"; rtn.reference_body_id="b"; rtn.frame=Frame::RTN;
    rtn.vector={1.,0.,0.}; rtn.duration_s=1.;
    broken.schedule_many({rtn});
    rejects([&]{broken.remove_many({broken.handle("b")});});
    rejects([&]{broken.advance_to(.05);});
    CHECK(broken.time_s()==0. && broken.events().size()==1);

    // A failure after advancing must retain the previous accepted polynomial.
    World overflow({}, {ball("a",0,1)});
    const double huge=std::numeric_limits<double>::max();
    overflow.schedule_many({Impulse{"a",2.,{huge,0,0},.8},
                            Impulse{"a",2.,{huge,0,0},std::nullopt}});
    overflow.advance_to(1.);
    const auto old=overflow.sample({.125,.75});
    rejects([&]{ overflow.advance_to(2.); });
    CHECK(overflow.time_s()==1. && overflow.state().mass_kg[0]==1.);
    CHECK(overflow.events().empty() && overflow.sample({.125,.75})==old);
    overflow.cancel_at("a",1.5);
    overflow.advance_to(2.);
    near(overflow.state().rows[0][0],2.);
}

void controls() {
    World w({}, {ball("a",0.,0.)});
    Force f;
    f.body_id="a"; f.start_s=.03; f.duration_s=1.; f.vector={1.,0.,0.};
    f.mass_kg=Polynomial{1.,0.,0.};
    w.schedule_many({f});
    w.advance_to(.1);
    f.start_s=.29;
    f.vector={0.,1.,0.};
    w.replace_at("a",.29,{f});
    w.advance_to(.31);
    near(w.state().rows[0][3],.26);
    near(w.state().rows[0][4],.02);
    CHECK(w.events(0,"force.end").at(0).time_s==.29);
    auto small=ball("a",0,0);
    small.inertial_mass_kg=1e-15;
    World tiny({}, {small});
    f.mass_kg=Polynomial{1e-13,0.,0.};
    rejects([&]{ tiny.schedule_many({f}); });
    CHECK(tiny.revision()==0);
    World loads({}, {ball("a",0.,0.)});
    f.mass_kg.reset();
    f.start_s=0.; f.vector={2.,0.,0.};
    auto second=f;
    second.start_s=.5; second.vector={-1.,0.,0.};
    loads.schedule_many({f,second});
    loads.advance_to(2.);
    near(loads.state().rows[0][3],1.);
}

void selected_rows() {
    World w({}, {ball("a",0.,1.),ball("b",10.,-3.),ball("c",12.,1.)});
    w.schedule_many({Impulse{"b",1.,{0.,2.,0.},{}}});
    w.advance_to(1.);
    const auto all=w.sample({.5,1.,0.});
    const auto part=w.sample_ranges({{1.,1,2},{0.,0,1},{.5,2,1},{1.,1,1}});
    CHECK(part==std::vector<Row>({all[1][1],all[1][2],all[2][0],all[0][2],all[1][1]}));
    CHECK(part[0][4]==0. && w.state().rows[1][4]==2.);
    CHECK(w.sample_ranges({}).empty());
    rejects([&]{w.sample_ranges({{0.,0,0}});});
    rejects([&]{w.sample_ranges({{0.,2,2}});});
    rejects([&]{w.sample_ranges({{1.,0,1},{2.,0,1}});});
    rejects([&]{w.sample_ranges({{0.,1,std::numeric_limits<std::size_t>::max()}});});
    rejects([&]{w.sample_ranges({{std::numeric_limits<double>::quiet_NaN(),0,1}});});
    CHECK(w.time_s()==1. && w.sample({.5,1.,0.})==all);

    WorldSpec spec; spec.contacts=true;
    auto ghost=ball("no-shape",1.e7,0.);
    ghost.radius_m=0.;
    auto a=ball("offset",0.,2.);
    a.shape_center_m={.5,0.,0.};
    World shaped(spec,{ghost,a,ball("b",2.,0.)});
    Force load;
    load.body_id=a.id; load.duration_s=1.; load.mass_kg=Polynomial{1.,-.1,0.};
    shaped.schedule_many({load});
    shaped.advance_to(.5);
    auto hits=shaped.events(0,"contact.begin");
    CHECK(hits.size()==1 && hits[0].bodies[0]=="offset" && hits[0].bodies[1]=="b");
    near(hits[0].time_s,.25,1.e-6);
}

void simultaneous() {
    WorldSpec spec;
    spec.contacts=true;
    std::vector<BodySpec> inputs;
    for (int i=0;i<32;++i) {
        inputs.push_back(ball("a"+std::to_string(i),i*100.,100.));
        inputs.push_back(ball("b"+std::to_string(i),i*100.+2.,0.));
    }
    World world(spec,inputs);
    world.step_ticks();
    const auto hits=world.events(0,"contact.begin");
    CHECK(hits.size()==32);
    for (const auto& e:hits) near(e.time_s,.01,1e-7);
    CHECK(world.events(hits.back().sequence).empty());
}
} // namespace

int main(int argc,char** argv) {
    if (argc==2 && !std::strcmp(argv[1],"--flight-frames")) {
        std::cout.write("TOG_FLT1",8).flush();
        char header[12];
        std::cin.read(header,sizeof(header));
        return 0;
    }
    lifecycle();
    programs();
    controls();
    rollback();
    selected_rows();
    simultaneous();
}
