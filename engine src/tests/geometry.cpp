#include "../native/contact.hpp"

#include <algorithm>
#include <cmath>
#include <stdexcept>

namespace {
using namespace orbit;
using orbit::detail::Geometry;

void check(bool ok) {
    if (!ok) throw std::runtime_error("Geometry check failed");
}

template<class Fn> void rejects(Fn fn) {
    try { fn(); }
    catch (const std::invalid_argument&) { return; }
    throw std::runtime_error("Invalid geometry was accepted");
}

template<std::size_t N>
void near(const std::array<double, N>& actual, const std::array<double, N>& expected) {
    for (std::size_t j = 0; j < N; ++j)
        check(std::abs(actual[j]-expected[j]) < 1.e-12);
}

void mixed_profiles() {
    BodySpec body;
    body.id = "two";
    body.inertial_mass_kg = 30.;
    // A point at x=2 moves the COM to x=1 when total mass reaches 20.
    // At that boundary the load adds 20 kg m² around each transverse axis.
    body.mass_stages = {
        {20., 10., {}, {2.,0.,0.}, {1.,1.,1.,0.,0.,0.}, {}},
        {30., 20., {1.,0.,0.}, {3.,2.,0.}, {1.,21.,21.,0.,0.,0.}, {.25,.25,.25}},
    };
    BodySpec one = body;
    one.id = "one";
    one.inertial_mass_kg = 10.;
    one.mass_stages.resize(1);
    BodySpec sphere;
    sphere.id = "simple";
    sphere.radius_m = 2.;
    Geometry geometry({body, sphere, one}, 0);
    State s;
    s.mass_kg = {30.,5.,10.};
    geometry.properties(s);
    near(s.centers_m.at(0), {5./3, 2./3, 0.});
    near(s.inertia_kg_m2.at(0), {3.5+80./3, 23.5+80./3, 23.5+160./3, -80./3, 0., 0.});
    near(s.inertia_kg_m2.at(1), {8.,8.,8.,0.,0.,0.});
    near(s.inertia_kg_m2.at(2), {1.,1.,1.,0.,0.,0.});
    s.mass_kg[0] = 20.;
    geometry.properties(s);
    near(s.centers_m.at(0), {1.,0.,0.});
    near(s.inertia_kg_m2.at(0), {1.,21.,21.,0.,0.,0.});
    geometry.validate_mass_range(0, 10., 30.);
    rejects([&] { geometry.validate_mass_range(2, 10., 30.); });
    s.mass_kg[0] = 9.;
    rejects([&] { geometry.properties(s); });
    body.mass_stages[1].center_m = {};
    rejects([&] { Geometry({body}, 0); });
    one.mass_stages[0].specific_m2 = {1.,0.,0.};
    rejects([&] { Geometry({one}, 0); });
    one.mass_stages[0].specific_m2 = {};
    one.mass_stages[0].inertia_kg_m2 = {2.,2.,2.,3.,0.,0.};
    rejects([&] { Geometry({one}, 0); });
}

void rotation() {
    const double pi = std::acos(-1.);
    BodySpec b;
    b.id = "rotor";
    b.radius_m = 1.;
    b.orientation_xyzw = {0., 0., std::sqrt(.5), std::sqrt(.5)};
    b.angular_velocity_rad_s = {pi,0.,0.};
    b.epoch_s = 3.;
    Geometry centered({b}, 0);
    State s;
    s.time_s = 3.5;
    s.mass_kg = {1.};
    centered.properties(s);
    // Initial Z-quarter-turn followed by a body-local X-quarter-turn.
    near(s.orientations_xyzw.at(0), {.5,.5,.5,.5});
    std::vector<double> times;
    centered.add_edges(3., 3.5, times);
    check(times.empty());
    b.shape_center_m = {0.,1.,0.};
    Geometry offset({b}, 0);
    offset.add_edges(3., 3.5, times);
    times.push_back(3.5);
    double prev = 3.;
    for (double t : times) {
        check(t > prev && (t-prev)*pi <= pi/1800 + 1.e-14);
        prev = t;
    }
    b.orientation_xyzw = {};
    rejects([&] { Geometry({b}, 0); });
}
} // namespace

int main() {
    mixed_profiles();
    rotation();
}
