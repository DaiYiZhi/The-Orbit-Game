// End-to-end C++ plugin stress, independent of the old FlightWorld oracle.
// Each body runs three real controllers. Gravity is off in this analytic test.
#include <orbit/host.hpp>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <iostream>
#include <stdexcept>

using namespace orbit;
using Clock=std::chrono::steady_clock;
static double ms(Clock::time_point from) {
    return std::chrono::duration<double,std::milli>(Clock::now()-from).count();
}

int main(int argc,char** argv) {
    const bool staged=argc==4 && std::string(argv[3])=="--staged";
    if (argc!=3 && !staged) throw std::invalid_argument("Expected mods root and JoltConsumer [--staged]");
    constexpr int n=1000, measured=120, warmup=20;
    const std::filesystem::path root=argv[1];
    WorldSpec spec;
    spec.contacts=true;
    spec.jolt_executable=argv[2];
    std::vector<BodySpec> bodies(n);
    for (int i=0;i<n;++i) {
        auto& b=bodies[i];
        b.id="probe-"+std::to_string(i);
        b.inertial_mass_kg=1000.;
        b.position_m={149597870700.,0.,i*100.};
        b.radius_m=1.;
        b.inertia_kg_m2=Tensor{1.,1.,1.,0.,0.,0.};
        if (staged) {
            b.mass_stages={{995.,980.,{},{},{.8,.8,.8,0.,0.,0.},{.01,.01,.01}},
                           {1000.,995.,{},{},{.95,.95,.95,0.,0.,0.},{.01,.01,.01}}};
            b.enable_profile_rotation();
        }
    }
    BodySpec star;
    star.id="sun";
    bodies.push_back(star);
    const auto start=Clock::now();
    Host host(spec,bodies);
    host.load({root/"sunlight",root/"propulsion",root/"attitude"});
    for (int i=0;i<n;++i) {
        const auto h=host.handle(bodies[i].id);
        host.command("sunlight","enable",h,{2.,.5});
        host.command("attitude","hold",h,{0.,0.,std::sin(.1),std::cos(.1),2.,1.});
        const auto p=host.command("propulsion","preview",h,{0.,1000.,0.,1000./9.80665,980.,10.});
        host.command("propulsion","confirm",h,{p.at(0),1.});
    }
    const double setup=ms(start);
    std::vector<double> samples;
    std::uint64_t cursor=0;
    for (int i=0;i<warmup+measured;++i) {
        const auto begin=Clock::now();
        const auto step=host.step_ticks();
        if (i>=warmup) samples.push_back(ms(begin));
        if (!host.events(cursor,"contact.begin").empty())
            throw std::runtime_error("Unexpected contact");
        cursor=step.last_sequence;
        host.discard_events_through(cursor);
    }
    const auto s=host.state();
    if (s.time_s!=7. || !host.events(cursor).empty())
        throw std::runtime_error("Unexpected physical outcome");
    for (int i=0;i<n;++i) {
        if (std::abs(s.mass_kg[i]-993.)>1.e-9 || std::abs(s.inertia_kg_m2[i][0]-(staged?.93:1.))>1.e-10 ||
            s.rows[i][3]<.0069 ||
            std::abs(s.rows[i][4]-1000.*std::log(1000./993.))>1.e-8 ||
            std::abs(s.orientations_xyzw[i][2]-std::sin(.1))>.01)
            throw std::runtime_error("Missing control effect at body "+std::to_string(i));
    }
    for (const auto& mod:host.mods()) {
        auto status=host.command(mod,"status",host.handle("probe-999"));
        if (status.at(1)!=(mod=="attitude"?140.:7.) || status.at(2)!=140.)
            throw std::runtime_error("Unexpected mod scheduling count");
    }
    std::sort(samples.begin(),samples.end());
    std::cout << "{\"staged\":" << (staged?"true":"false") << ",\"bodies\":" << n << ",\"controllers\":3000,\"warmup_ticks\":" << warmup
              << ",\"sample_ticks\":" << measured << ",\"setup_ms\":" << setup
              << ",\"p50_ms\":" << samples[59] << ",\"p95_ms\":" << samples[113]
              << ",\"p99_ms\":" << samples[118] << ",\"max_ms\":" << samples.back()
              << ",\"over_50_ms\":" << std::count_if(samples.begin(),samples.end(),[](auto x){return x>50.;})
              << "}\n";
}
