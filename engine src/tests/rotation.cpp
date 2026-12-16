#include <orbit/engine.hpp>

#include <cmath>
#include <cstring>
#include <iostream>
#include <stdexcept>

namespace {
using namespace orbit;

void check(bool valid) {
    if (!valid) throw std::runtime_error("Unexpected rotational result");
}
void near(double a, double b, double tolerance=2e-10) {
    if (!(std::abs(a-b)<=tolerance))
        throw std::runtime_error("Rotation mismatch: "+std::to_string(a)+" vs "+std::to_string(b));
}
template<std::size_t N>
void near(const std::array<double,N>& a,const std::array<double,N>& b) {
    for (std::size_t i=0;i<N;++i) near(a[i],b[i]);
}
template<class Fn>
void rejects(Fn f) {
    try { f(); } catch (const std::exception&) { return; }
    throw std::runtime_error("Invalid rotation accepted");
}

BodySpec rotor() {
    BodySpec body;
    body.id="rotor";
    body.inertial_mass_kg=2.;
    body.inertia_kg_m2=Tensor{2.,2.,2.,0.,0.,0.};
    return body;
}

Torque z_torque() {
    Torque torque;
    torque.body_id="rotor";
    torque.duration_s=2.;
    torque.vector={0.,0.,2.};
    return torque;
}

void torque_and_rebind() {
    BodySpec marker;
    marker.id="first";
    World world({}, {marker,rotor()});
    auto tau=z_torque();
    tau.rate={0.,0.,2.};
    world.schedule_many({tau});
    world.advance_to(.5);
    auto fork=World::fork(world.checkpoint());
    fork.cancel_at("rotor",1.);
    fork.advance_to(2.);
    // alpha=1+t up to t=1. Then coast at 1.5 rad/s.
    auto s=fork.state();
    near(s.angular_velocity_rad_s[1],{0.,0.,1.5});
    near(s.angular_momentum_kg_m2_s[1],{0.,0.,3.});
    const double half=(.5+1./6+1.5)/2;
    near(s.orientations_xyzw[1],{0.,0.,std::sin(half),std::cos(half)});
    near(s.rows[1],Row{});
    near(world.state().angular_velocity_rad_s[1][2],.625);

    // Surviving IDs carry the live attitude even when their slots change.
    const auto before=world.state();
    world.remove_many({world.handle("first")});
    check(world.state().orientations_xyzw[0]==before.orientations_xyzw[1]);
    world.advance_to(2.);
    near(world.state().angular_velocity_rad_s[0][2],4.);
    world.remove_many({world.handle("rotor")});
    world.spawn_many({rotor()});
    near(world.state().orientations_xyzw[0],{0.,0.,0.,1.});
    near(world.state().angular_momentum_kg_m2_s[0],Vec3{});
}

void body_axes() {
    auto body=rotor();
    const double r=std::sqrt(.5);
    body.orientation_xyzw={0.,0.,r,r};
    auto load=z_torque();
    load.body_frame=true;
    load.vector={2.,0.,0.};
    World world({}, {body});
    world.schedule_many({load});
    world.advance_to(1.);
    auto s=world.state();
    near(s.angular_momentum_kg_m2_s[0],{0.,2.,0.});
    near(s.angular_velocity_rad_s[0],{1.,0.,0.});
    near(s.orientations_xyzw[0],{r*std::sin(.25),r*std::sin(.25),r*std::cos(.25),r*std::cos(.25)});
}

void free_asymmetric_body() {
    auto body=rotor();
    body.inertia_kg_m2=Tensor{2.,3.,4.,.2,0.,.1};
    body.angular_velocity_rad_s={.3,.4,.5};
    World world({}, {body});
    const auto initial=world.state();
    near(initial.angular_momentum_kg_m2_s[0],{.68,1.31,2.04});
    world.advance_to(8.);
    const auto s=world.state();
    check(s.angular_momentum_kg_m2_s==initial.angular_momentum_kg_m2_s);
    const auto [x,y,z]=s.angular_velocity_rad_s[0];
    check(std::abs(x-.3)>1e-3);
    near(2*x*x+3*y*y+4*z*z+.4*x*y+.2*y*z, .3*.68+.4*1.31+.5*2.04);
    const auto [a,b,c,d]=s.orientations_xyzw[0];
    near(a*a+b*b+c*c+d*d,1.,1e-14);
}

void off_center_force() {
    World world({}, {rotor()});
    Force f;
    f.body_id="rotor";
    f.duration_s=1.;
    f.vector={0.,2.,0.};
    f.application_point_m=Vec3{1.,0.,0.};
    world.schedule_many({f});
    world.advance_to(1.);
    auto s=world.state();
    near(s.rows[0],{0.,.5,0.,0.,1.,0.});
    // Rotating lever under constant inertial force: theta''=cos(theta).
    // The first integral omega^2 = 2 sin(theta) catches a frozen lever.
    const double omega=s.angular_velocity_rad_s[0][2];
    const auto& q=s.orientations_xyzw[0];
    check(omega>.9 && omega<1.);
    near(omega*omega,4*q[2]*q[3]);
    near(s.angular_momentum_kg_m2_s[0],{0.,0.,2*omega});
    f.start_s=1.;
    f.acceleration=true;
    rejects([&]{world.schedule_many({f});});
}

void rotating_contact() {
    auto body=rotor();
    body.radius_m=.05;
    body.shape_center_m={1.,0.,0.};
    BodySpec target;
    target.id="target";
    target.radius_m=.05;
    target.position_m={0.,1.,0.};
    WorldSpec spec;
    spec.contacts=true;
    World world(spec, {body,target});
    world.schedule_many({z_torque()});
    world.advance_to(2.);
    const auto events=world.events(0,"contact.begin");
    check(events.size()==1);
    // Centre follows the unit circle with theta=t^2/2.
    const double angle=std::acos(-1.)/2-2*std::asin(.05);
    near(events[0].time_s,std::sqrt(2*angle),2e-6);
    near(world.state().orientations_xyzw[0],{0.,0.,std::sin(1.),std::cos(1.)});
    World isolated({}, {body,target});
    isolated.schedule_many({z_torque()});
    isolated.advance_to(2.);
    check(isolated.state().orientations_xyzw==world.state().orientations_xyzw);

    // The contact process fails after the angular window has been staged.
    spec.jolt_executable="/proc/self/exe";
    World broken(spec,{body,target});
    broken.schedule_many({z_torque()});
    const auto before=broken.state();
    rejects([&]{broken.advance_to(.05);});
    check(broken.time_s()==0 && broken.state().orientations_xyzw==before.orientations_xyzw);
    check(broken.state().angular_momentum_kg_m2_s==before.angular_momentum_kg_m2_s);
}

BodySpec staged() {
    auto b=rotor();
    b.inertial_mass_kg=3.;
    b.mass_stages={{2.,1.,{},{},{1.,1.,1.,0.,0.,0.},{1.,1.,1.}},
                   {3.,2.,{},{},{2.,2.,2.,0.,0.,0.},{2.,2.,2.}}};
    b.enable_profile_rotation();
    return b;
}

Force drain() {
    Force f;
    f.body_id="rotor";
    f.mass_kg=Polynomial{3.,-1.,0.};
    f.duration_s=2.;
    return f;
}

void staged_rotation() {
    auto b=staged();
    World world({}, {b});
    // Izz = 4-2t until 1, then 3-t. Torque = 2 throughout.
    world.schedule_many({drain(),z_torque()});
    world.advance_to(.6);
    auto branch=World::fork(world.checkpoint());
    world.advance_to(2.);
    branch.advance_to(2.);
    const auto end=world.state();
    check(end.rotational[0] && end.orientations_xyzw==branch.state().orientations_xyzw);
    near(end.angular_velocity_rad_s[0][2],3.*std::log(2.));
    near(end.angular_momentum_kg_m2_s[0][2],3.*std::log(2.));
    near(end.mass_kg[0],1.);
    near(end.rows[0],Row{});

    b.angular_velocity_rad_s={0.,0.,.25};
    World coast({}, {b});
    coast.schedule_many({drain()});
    coast.advance_to(2.);
    near(coast.state().angular_velocity_rad_s[0][2],.25);
    near(coast.state().angular_momentum_kg_m2_s[0][2],.25);
    near(coast.state().orientations_xyzw[0][2],std::sin(.25));

    World jump({}, {b});
    jump.schedule_many({Impulse{"rotor",.5,{},1.}});
    jump.advance_to(.5);
    near(jump.state().angular_velocity_rad_s[0][2],.25);
    near(jump.state().angular_momentum_kg_m2_s[0][2],.25);
    near(jump.state().orientations_xyzw[0][2],std::sin(.0625));
    auto curve=drain();
    curve.mass_kg=Polynomial{3.,-8.,8.};
    curve.duration_s=1.;
    World twice({}, {b});
    twice.schedule_many({curve,z_torque()});
    twice.advance_to(1.);
    auto split=World({}, {b});
    split.schedule_many({curve,z_torque()});
    for (int i=1;i<=100;++i) split.advance_to(i/100.);
    near(twice.state().angular_velocity_rad_s[0],split.state().angular_velocity_rad_s[0]);
    near(twice.state().orientations_xyzw[0],split.state().orientations_xyzw[0]);
    b.mass_stages[0].inertia_kg_m2={};
    b.enable_profile_rotation();
    rejects([&]{World bad({}, {b});});
    b=staged();
    b.inertia_kg_m2=Tensor{4.,4.,4.,0.,0.,0.};
    rejects([&]{World bad({}, {b});});
    b.inertia_kg_m2.reset();
    World kinematic({}, {b});
    check(!kinematic.state().rotational[0]);
    rejects([&]{kinematic.schedule_many({z_torque()});});
}

void staged_asymmetric_top() {
    auto b=rotor();
    b.angular_velocity_rad_s={.3,.4,.5};
    b.inertia_kg_m2=Tensor{2.,3.,4.,.2,0.,.1};
    World reference({}, {b});
    b.mass_stages={{3.,1.,{},{},*b.inertia_kg_m2,{}}};
    b.enable_profile_rotation();
    World profile({}, {b});
    auto load=z_torque();
    load.body_frame=true;
    load.rate={.15,-.25,.05};
    for (auto* w:{&reference,&profile}) {
        w->schedule_many({load});
        w->advance_to(5.);
    }
    const auto a=reference.state(), c=profile.state();
    near(c.angular_momentum_kg_m2_s[0],a.angular_momentum_kg_m2_s[0]);
    near(c.angular_velocity_rad_s[0],a.angular_velocity_rad_s[0]);
    near(c.orientations_xyzw[0],a.orientations_xyzw[0]);
}

void mounted_thrust() {
    auto b=staged();
    b.angular_velocity_rad_s={0.,0.,1.};
    Force thrust;
    thrust.body_id=b.id;
    thrust.vector={3.,0.,0.};
    thrust.duration_s=1.;
    thrust.frame=Frame::Body;
    World turning({}, {b});
    turning.schedule_many({thrust});
    turning.advance_to(1.);
    // Integral of [cos t, sin t] in inertial axes.
    near(turning.state().rows[0],{1.-std::cos(1.),1.-std::sin(1.),0.,std::sin(1.),1.-std::cos(1.),0.});

    b.angular_velocity_rad_s={};
    b.mass_stages={{3.,1.,{},{2.,0.,0.},{1.,1.,1.,0.,0.,0.},{}}};
    // Fixed nozzle at x=2. Relative arm = 2/m, Izz=5-4/m.
    // omega' = 2/(5m-4) with m=3-t.
    auto nozzle=drain();
    nozzle.frame=Frame::MountedBody;
    nozzle.vector={0.,1.,0.};
    nozzle.application_point_m=Vec3{2.,0.,0.};
    World mounted({}, {b});
    mounted.schedule_many({nozzle});
    mounted.advance_to(2.);
    near(mounted.state().angular_velocity_rad_s[0][2],.4*std::log(11.));
    near(mounted.state().centers_m[0],Vec3{});
    check(mounted.state().rows[0][3]<0. && mounted.state().rows[0][4]>0.);
    World fixed({}, {b});
    nozzle.frame=Frame::MountedInertial;
    fixed.schedule_many({nozzle});
    fixed.advance_to(2.);
    near(fixed.state().rows[0][4],std::log(3.));
    const auto rate=fixed.state().angular_velocity_rad_s[0][2];
    check(rate>0. && rate<mounted.state().angular_velocity_rad_s[0][2]);
    nozzle.application_point_m.reset();
    World unmounted({}, {b});
    rejects([&]{unmounted.schedule_many({nozzle});});
}

void staged_contact() {
    auto b=staged();
    b.radius_m=.05;
    b.shape_center_m={1.,0.,0.};
    b.angular_velocity_rad_s={0.,0.,1.};
    BodySpec target;
    target.id="target";
    target.radius_m=.05;
    target.position_m={0.,1.,0.};
    WorldSpec spec;
    spec.contacts=true;
    World world(spec,{b,target});
    world.schedule_many({drain()});
    world.advance_to(2.);
    near(world.events(0,"contact.begin").at(0).time_s,std::acos(-1.)/2-2*std::asin(.05),2.e-6);
    spec.jolt_executable="/proc/self/exe";
    World broken(spec,{b,target});
    broken.schedule_many({drain(),z_torque()});
    const auto before=broken.state();
    rejects([&]{broken.advance_to(.05);});
    const auto after=broken.state();
    check(after.time_s==0. && after.mass_kg==before.mass_kg &&
          after.orientations_xyzw==before.orientations_xyzw &&
          after.angular_momentum_kg_m2_s==before.angular_momentum_kg_m2_s);
}

void invalid_inputs() {
    auto body=rotor();
    body.inertia_kg_m2=Tensor{0.,2.,2.,0.,0.,0.};
    rejects([&]{World invalid({}, {body});});
    body.inertia_kg_m2=Tensor{1.,1.,3.,0.,0.,0.};
    rejects([&]{World invalid({}, {body});});
    body.inertia_kg_m2.reset();
    World kinematic({}, {body});
    rejects([&]{kinematic.schedule_many({z_torque()});});
}
} // namespace

int main(int argc,char** argv) {
    if (argc==2 && !std::strcmp(argv[1],"--flight-frames")) {
        std::cout.write("TOG_FLT1",8).flush();
        char header[12];
        std::cin.read(header,sizeof(header));
        return 0;
    }
    torque_and_rebind();
    body_axes();
    free_asymmetric_body();
    off_center_force();
    rotating_contact();
    staged_rotation();
    staged_asymmetric_top();
    mounted_thrust();
    staged_contact();
    invalid_inputs();
}
