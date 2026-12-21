#include <orbit/engine.hpp>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <unistd.h>

extern "C" {
#define restrict __restrict__
#include "rebound.h"
#undef restrict
}

namespace {
using namespace orbit;
constexpr double G = 6.67430e-11;

void check(bool ok, const char* message) {
    if (!ok) throw std::runtime_error(message);
}

void close_to(double actual, double expected, double tolerance, const char* message) {
    if (!(std::abs(actual-expected) <= tolerance)) {
        std::cerr.precision(17);
        std::cerr << message << " expected " << expected << ", got " << actual << '\n';
        throw std::runtime_error(message);
    }
}

template<class Fn> void rejects(Fn fn, const char* message) {
    try { fn(); }
    catch (const std::invalid_argument&) { return; }
    throw std::runtime_error(message);
}

BodySpec body(const char* name, double mass, Vec3 position, Vec3 velocity) {
    BodySpec b;
    b.id = name;
    b.position_m = position;
    b.velocity_m_s = velocity;
    b.inertial_mass_kg = mass > 0. ? mass : 1.;
    b.gravity_mass_kg = mass;
    return b;
}

void circular_binary() {
    // Separation 10 m, angular frequency 1 rad/s. Both masses must move.
    const std::vector<BodySpec> bodies{
        body("major", 750./G, {-2.5,0.,0.}, {0.,-2.5,0.}),
        body("minor", 250./G, {7.5,0.,0.}, {0.,7.5,0.})
    };
    const Vec3 offset{4096., -2048., 128.}, drift{3., -1., .5};
    auto moved = bodies;
    for (auto& b : moved) {
        for (int j = 0; j < 3; ++j) {
            b.position_m[j] += offset[j];
            b.velocity_m_s[j] += drift[j];
        }
    }
    World direct(WorldSpec{}, bodies), translated(WorldSpec{}, moved);
    for (int quarter = 1; quarter <= 4; ++quarter) {
        const double t = quarter * std::acos(-1.) / 2.;
        direct.advance_to(t);
        translated.advance_to(t);
        const auto a = direct.state(), b = translated.state();
        check(a.time_s == t && b.time_s == t, "Circular orbit clock");
        for (std::size_t i = 0; i < bodies.size(); ++i) {
            const double x = bodies[i].position_m[0];
            const double c = x*std::cos(t), s = x*std::sin(t);
            const Row analytic{c,s,0.,-s,c,0.};
            for (int j = 0; j < 6; ++j)
                close_to(a.rows.at(i)[j], analytic[j], 1.e-9, "Circular two-body state");
            for (int j = 0; j < 3; ++j) {
                close_to(b.rows.at(i)[j]-offset[j]-t*drift[j], a.rows.at(i)[j], 1.e-8, "Translated position");
                close_to(b.rows.at(i)[j+3]-drift[j], a.rows.at(i)[j+3], 1.e-8, "Boosted velocity");
            }
        }
    }
}

void compare_rebound(const std::vector<BodySpec>& bodies) {
    // Use the vendored API directly. The reference always sums *all* masses,
    // even when the SDK is able to optimize a contiguous massless tail.
    std::unique_ptr<reb_simulation, decltype(&reb_simulation_free)> ref(
        reb_simulation_create(), reb_simulation_free);
    check(ref != nullptr, "REBOUND allocation");
    ref->G = G;
    ref->gravity = reb_simulation::REB_GRAVITY_BASIC;
    ref->integrator = reb_simulation::REB_INTEGRATOR_IAS15;
    ref->exact_finish_time = 1;
    ref->N_active = -1;
    for (const auto& b : bodies) {
        reb_particle p{};
        p.m = b.gravity_mass_kg;
        p.x = b.position_m[0]; p.y = b.position_m[1]; p.z = b.position_m[2];
        p.vx = b.velocity_m_s[0]; p.vy = b.velocity_m_s[1]; p.vz = b.velocity_m_s[2];
        reb_simulation_add(ref.get(), p);
    }
    check(ref->N == bodies.size(), "Incomplete reference roster");
    World w(WorldSpec{}, bodies);
    for (const double t : {.01, .125, .5}) {
        check(reb_simulation_integrate(ref.get(), t) == REB_STATUS_SUCCESS, "Reference propagation");
        const auto progress = w.advance_to(t);
        const auto state = w.state();
        check(!progress.coverage_end && progress.time_s == t && state.time_s == ref->t, "N-body stop");
        check(state.rows.size() == bodies.size(), "N-body roster size");
        for (std::size_t i = 0; i < bodies.size(); ++i) {
            const auto& p = ref->particles[i];
            const Row expected{p.x,p.y,p.z,p.vx,p.vy,p.vz};
            check(state.ids.at(i) == bodies[i].id, "Particle order changed");
            check(state.mass_kg.at(i) == bodies[i].inertial_mass_kg, "Inertial mass changed");
            for (int j = 0; j < 6; ++j)
                close_to(state.rows[i][j], expected[j], j < 3 ? 1.e-10 : 1.e-12, "Direct REBOUND comparison");
            if (t == .5 && bodies[i].id == "tracer")
                check(state.rows[i][5] < -1.e-7, "A tiny positive gravity source was lost");
        }
    }
}

void strict_endpoint() {
    const auto a=std::ldexp(1.,-11), step=std::ldexp(a,-52);
    for (int i=1;i<=7;++i) {
        WorldSpec spec;
        spec.initial_time_s=1.5*step;
        World w(spec,{body("a",1.e3,{},{1.,0.,0.}),body("b",1.e7,{0.,100.,0.},{})});
        const double end=a+i*step;
        w.schedule_many({Impulse{"a",end,{.1,0.,0.},{}}});
        w.advance_to(end);
        check(w.time_s()==end && w.events(0,"impulse").size()==1,"Rounded step skipped impulse");
        check(w.state().rows[0][1]>0.,"Finite source ceased attracting its peer");
    }
}
void mixed_order() {
    const auto a=body("a",1.e13,{},{0.,-.4,0.});
    const auto b=body("b",3.e12,{200.,0.,0.},{0.,1.6,0.});
    auto x=body("x",0.,{300.,20.,10.},{0.,2.,0.});
    x.inertia_kg_m2=Tensor{1.,1.,1.,0.,0.,0.};
    x.angular_velocity_rad_s={0.,0.,.125};
    auto y=x;
    y.id="y"; // Same starting point is valid for two massless probes.
    y.inertia_kg_m2.reset();
    World mixed({}, {x,a,y,b}), sorted({}, {a,b,x,y});
    Force directed;
    directed.body_id="x"; directed.frame=Frame::Body; directed.vector={.04,.02,.01};
    directed.duration_s=2.;
    Force relative=directed;
    relative.body_id="y"; relative.reference_body_id="b"; relative.frame=Frame::RTN;
    for (auto* w:{&mixed,&sorted}) {
        w->schedule_many({directed,relative,Impulse{"y",.75,{0.,.2,0.},{}}});
        w->advance_to(.375);
    }
    auto saved=mixed.checkpoint();
    const std::vector<double> dense_times{.375,.374,.373,.372,.371,.370,.370,.371,.372,.373,.374,.375};
    const auto batch=mixed.sample(dense_times);
    for (std::size_t i=0;i<dense_times.size();++i)
        check(batch[i]==mixed.sample_ranges({{dense_times[i],0,4}}),"Batched coefficients changed an epoch");
    for (double time:{.75,1.,1.25}) {
        mixed.advance_to(time);
        sorted.advance_to(time);
        const auto s=mixed.state(), r=sorted.state();
        check(s.ids==std::vector<std::string>({"x","a","y","b"}),"Public ordering changed");
        check(s.rows==std::vector<Row>({r.rows[2],r.rows[0],r.rows[3],r.rows[1]}),"Mixed slot mapping");
        const auto point=mixed.sample_ranges({{time,2,2},{time,0,1}});
        const auto dense=sorted.sample({time}).front();
        check(point==std::vector<Row>({dense[3],dense[1],dense[2]}),"Dense mapping or impulse left limit");
    }
    // Reusing a retained snapshot must be independent of later rollback buffers.
    for (int i=0;i<2;++i) {
        auto copy=World::fork(saved);
        for (double time:{.75,1.,1.25}) copy.advance_to(time);
        check(copy.state().rows==mixed.state().rows && copy.events(0,"impulse").size()==1,
              "Retained predictor history or impulse changed after fork");
    }
}

void finite_mass() {
    const auto a = body("a", 1.e13, {}, {0.,-.4,0.});
    const auto b = body("b", 3.e12, {200.,0.,0.}, {0.,1.6,0.});
    const auto tiny = body("tiny", 1.e-6, {1000.,200.,0.}, {-.1,.3,0.});
    // Place the tracer ten micrometres above the tiny mass. A mass threshold
    // or a partition at the first zero-mass body would remove its Z signal.
    const auto tracer = body("tracer", 0., {1000.,200.,1.e-5}, tiny.velocity_m_s);
    compare_rebound({a,b,tiny});
    compare_rebound({a,b,tiny,tracer});
    compare_rebound({a,tracer,b,tiny});
    WorldSpec spec;
    spec.ias15_step=Ias15Step::Global;
    World global(spec,{a,b,tiny});
    global.advance_to(.5);
    auto copy=World::fork(global.checkpoint());
    global.advance_to(12.);
    copy.advance_to(12.);
    check(copy.state().rows==global.state().rows,"Global IAS15 checkpoint changed the orbit");
    spec.ias15_step=static_cast<Ias15Step>(99);
    rejects([&]{World bad(spec,{a,b});},"Accepted undefined IAS15 mode");
}

// Hermite knots at 0, 2 and 3 s, with a shortened final interval.
// x(t) = 100 + 6t + t^3, y(t) = 20 - 2t. SHA-256 pins header and FP64 bytes.
struct RailFixture {
    std::string path;
    explicit RailFixture(const std::string& length) {
        const std::string header =
            R"({"schema":"the_orbit_game.trajectory_rails.v2","version":2,"frame_count":3,"body_count":1,)"
            R"("sample_dt_seconds":2,"t_start_seconds":0,"t_end_seconds":3,"duration_seconds":3,)"
            R"("interpolation":"hermite-v1","units":{"position":")" + length +
            R"(","velocity":")" + length + R"(/s","radius":")" + length +
            R"(","time":"s","mass":"kg"},"frame":"ECLIPJ2000","observer":"SSB","abcorr":"NONE",)"
            R"("epoch":"2000-01-01T12:00:00 TDB","et_start_seconds_tdb":0,"source":{},)"
            R"("bodies":[{"body_id":"primary","mass_kg":12345678901,"radius":1}]})";
        const auto size = static_cast<std::uint32_t>(header.size());
        const double values[]{100,20,0,6,-2,0, 120,16,0,18,-2,0, 145,14,0,33,-2,0};
        std::string bytes("TOG_TRK2");
        bytes.append(reinterpret_cast<const char*>(&size), sizeof(size));
        bytes.append(header);
        bytes.append(reinterpret_cast<const char*>(values), sizeof(values));
        path = (std::filesystem::temp_directory_path() / "orbit rail-XXXXXX").string();
        const int fd = mkstemp(path.data());
        check(fd >= 0, "Creating temporary Rail");
        const bool written = write(fd, bytes.data(), bytes.size()) == static_cast<ssize_t>(bytes.size());
        if (close(fd) != 0 || !written) {
            std::remove(path.c_str());
            throw std::runtime_error("Writing temporary Rail");
        }
    }
    RailFixture(const RailFixture&) = delete;
    RailFixture& operator=(const RailFixture&) = delete;
    ~RailFixture() { std::remove(path.c_str()); }
};

void rail() {
    const RailFixture si("m"), km("km"), cm("cm"), unknown("ft");
    WorldSpec spec;
    spec.mode = Mode::Rail;
    spec.rail_path = si.path;
    spec.rail_sha256 = "4e8bc7c704a607371be3e9a6189e0f5f6a0ac99d4ac8259e2e977a413a51d6bb";
    World pure(spec);
    auto bad_mode=spec;
    bad_mode.ias15_step=Ias15Step::Global;
    rejects([&]{World bad(bad_mode);},"Unexpected Rail step policy");
    auto local = spec;
    local.origin = Origin{0., {100.,20.,0.}, {6.,-2.,0.}};
    World translated(local);
    for (const double t : {0., 1., 2., 2.5, 3.}) {
        if (t > 0.) {
            const double target = t == 3. ? 10. : t;
            for (auto* world : {&pure, &translated}) {
                const auto progress = world->advance_to(target);
                check(progress.time_s == t && progress.coverage_end == (t == 3.), "Rail coverage clamp");
            }
        }
        const auto a = pure.state(), b = translated.state();
        check(a.ids == std::vector<std::string>{"primary"} && b.ids == a.ids, "Pure Rail roster");
        const Row raw{100.+6.*t+t*t*t, 20.-2.*t, 0., 6.+3.*t*t, -2., 0.};
        const Row relative{t*t*t, 0., 0., 3.*t*t, 0., 0.};
        for (int j = 0; j < 6; ++j) {
            close_to(a.rows.at(0)[j], raw[j], 1.e-12, "Pure Rail Hermite state");
            close_to(b.rows.at(0)[j], relative[j], 1.e-12, "Translated Hermite state");
        }
    }
    rejects([&] { World invalid(spec, {body("source", 1.e-12, {200.,0.,0.}, {})}); },
            "Rail accepted a positive overlay gravity mass");
    // Pinned worlds may share the file only. A second world must use its
    // own origin, interpolation cache and gravitational softening.
    const auto probe=body("test",0.,{110.,20.,0.},{6.,-2.,0.});
    auto soft=spec;
    soft.softening_m=100.;
    World a(spec,{probe}), b(soft,{probe});
    a.advance_to(.5);
    b.advance_to(.5);
    check(a.state().rows.back()[0]<b.state().rows.back()[0],"Lost per-world softening");
    check(translated.state().rows.front()[0]==27.,"Shared Rail sample buffers");
    RailFixture replacement("m"), different("m");
    auto swapped=spec;
    swapped.rail_path=replacement.path;
    World original(swapped);
    // Same size and header, different final state.
    auto* file=std::fopen(different.path.c_str(),"r+b");
    const double altered=1.;
    check(file && !std::fseek(file,-long(sizeof(double)),SEEK_END) &&
          std::fwrite(&altered,sizeof(double),1,file)==1 && !std::fclose(file),"Changing Rail fixture");
    std::filesystem::rename(different.path,replacement.path);
    rejects([&]{World changed(swapped);},"Reused a stale pin after replacement");
    rejects([&]{World::fork(original.checkpoint());},"Fork missed a replaced Rail");
    original.advance_to(3.);
    check(original.state().rows.front().back()==0.,"Replacement changed a live mapping");
    spec.rail_sha256[0] = '0';
    rejects([&] { World invalid(spec); }, "Rail accepted an incorrect digest");
    spec.rail_path = km.path;
    spec.rail_sha256 = "4b4b7b71bbfa473c2dd40754c0f652d10a6ae5f33b16281ffda7b5c433797eec";
    for (const double factor:{1000.,.01}) {
        if (factor==.01) {
            spec.rail_path=cm.path;
            spec.rail_sha256.clear();
        }
        World scaled(spec);
        scaled.advance_to(3.);
        close_to(scaled.specification().front().radius_m,factor,1.e-12,"Rail radius conversion");
        const auto frames=scaled.sample({0.,1.,2.5,2.5,3.});
        check(scaled.sample_ranges({{2.5,0,1},{1.,0,1},{2.5,0,1}})==
              std::vector<Row>({frames[2][0],frames[1][0],frames[3][0]}),"Selected Rail sampling");
        for (size_t i=0;i<frames.size();++i) {
            const auto t=std::array<double,5>{0.,1.,2.5,2.5,3.}[i];
            const Row raw{100.+6.*t+t*t*t,20.-2.*t,0.,6.+3.*t*t,-2.,0.};
            for (int j=0;j<6;++j) close_to(frames[i][0][j],raw[j]*factor,1.e-9,"Rail SI conversion");
        }
        auto relative=spec;
        relative.origin=Origin{0.,{100.*factor,20.*factor,0.},{6.*factor,-2.*factor,0.}};
        World offset(relative);
        offset.advance_to(2.5);
        close_to(offset.state().rows[0][0],15.625*factor,1.e-9,"Rail origin conversion");
    }
    spec.rail_path=unknown.path;
    rejects([&] { World invalid(spec); }, "Rail accepted an unsupported length unit");
}
} // namespace

int main() {
    try {
        circular_binary();
        strict_endpoint();
        finite_mass();
        mixed_order();
        rail();
    } catch (const std::exception& e) {
        std::cerr << "Orbit physics check failed: " << e.what() << '\n';
        return 1;
    }
}
