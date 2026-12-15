#include "../extensions/propulsion.hpp"

#include <cmath>
#include <stdexcept>

namespace {
using namespace orbit;
using namespace orbit::propulsion;
constexpr double isp = 1000. / standard_gravity_m_s2;

void check(bool ok) {
    if (!ok) throw std::runtime_error("Propulsion check failed");
}

void near(double actual, double expected, double tolerance = 1.e-10) {
    check(std::abs(actual - expected) <= tolerance);
}

template<class Fn> void rejects(Fn fn) {
    try { fn(); }
    catch (const std::invalid_argument&) { return; }
    throw std::runtime_error("Invalid propulsion input was accepted");
}

void curve_and_jump() {
    // 20 kN s to the first knot, then 30 kN s. The kick at cutoff
    // precedes the next thrust even when specified after it.
    Burn ramp{3., isp, {0., 2., 0.}, {{0., 1000.}, {10., 3000.}, {30., 0.}}, Frame::RTN, "ref"};
    Burn tail{33., isp, {1., 0., 0.}, {{0., 500.}, {4., 500.}}, Frame::VNB, "ref"};
    Kick kick{33., isp, {0., 0., 1000. * std::log(950./940.)}};
    Plan plan("body", 900., 100., {ramp, tail, kick});
    check(plan.inputs().size() == 4);
    const auto& first = std::get<Force>(plan.inputs().at(0));
    check(first.frame == Frame::RTN && first.reference_body_id == "ref");
    near(first.vector[1], 1000.);
    near(first.rate[1], 200.);
    near(first.mass_kg->at(2), -.1);
    check(std::get<Force>(plan.inputs().back()).frame == Frame::VNB);
    near(plan.fuel_at(0.), 100.);
    near(plan.fuel_at(8.), 92.5);
    near(plan.fuel_at(13.), 80.);
    near(plan.fuel_at(33., Side::Left), 50.);
    near(plan.fuel_at(33., Side::Right), 40.);
    near(plan.fuel_at(200.), 38.);
    near(plan.replace_at(33., {}).fuel_at(200.), 50.);
    near(plan.replace_at(8., {}).fuel_at(200.), 92.5);
    near(plan.fuel_at(200.), 38.);

    rejects([&] { Plan("body", 990., 10., {ramp}); });
    rejects([&] { Plan("body", 990., 1., {kick}); });
    rejects([&] { Plan("body", 900., 100., {kick, kick}); });
    rejects([&] { plan.replace_at(34., {kick}); });
    rejects([&] { plan.replace_at(20., {Kick{22., isp, {1000., 0., 0.}}}); });
    rejects([&] { Plan("body", 900., 100., {ramp, Kick{12., isp, {1., 0., 0.}}}); });
    ramp.thrust[1].elapsed_s = 0.;
    rejects([&] { Plan("body", 900., 100., {ramp}); });
}

void revise_while_burning() {
    Plan original("body", 800., 200., {Burn{1., isp, {1.,0.,0.}, {{0.,1000.}, {100.,1000.}}}});
    BodySpec body;
    body.id = original.body_id();
    body.inertial_mass_kg = original.initial_mass_kg();
    World world(WorldSpec{}, {body});
    world.schedule_many(original.inputs());
    world.advance_to(26.);
    near(world.state().mass_kg.at(0), 975.);
    auto uninterrupted = World::fork(world.checkpoint());
    const auto next = original.replace_at(51., {
        Kick{51., isp, {0., 10., 0.}},
        Burn{51., isp, {0., 1., 0.}, {{0., 500.}, {20., 500.}}}
    });
    world.replace_at(next.body_id(), 51., next.suffix());
    near(world.state().mass_kg.at(0), 975.);
    world.advance_to(72.);
    const auto after = world.state();
    const double post = 950. * std::exp(-.01);
    near(next.mass_at(51., Side::Left), 950.);
    near(next.mass_at(51., Side::Right), post);
    near(after.mass_kg.at(0), post - 10.);
    near(after.mass_kg.at(0), next.mass_at(72.));
    near(after.rows.at(0)[3], 1000. * std::log(1000./950.), 1.e-7);
    near(after.rows.at(0)[4], 10. + 1000. * std::log(post/(post-10.)), 1.e-7);
    uninterrupted.advance_to(102.);
    const auto retained = uninterrupted.state();
    near(retained.mass_kg.at(0), 900.);
    near(retained.rows.at(0)[3], 1000. * std::log(1000./900.), 1.e-7);
    near(retained.rows.at(0)[4], 0.);
}
} // namespace

int main() {
    curve_and_jump();
    revise_while_burning();
}
