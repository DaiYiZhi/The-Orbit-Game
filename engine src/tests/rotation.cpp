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
    invalid_inputs();
}
