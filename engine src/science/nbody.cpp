// A standalone numerical experiment using only the public Orbit Engine API.
#include <orbit/engine.hpp>

#include <algorithm>
#include <array>
#include <charconv>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <locale>
#include <random>
#include <set>
#include <stdexcept>
#include <string_view>
#include <utility>

namespace {
using namespace orbit;
using Path = std::filesystem::path;
using Clock = std::chrono::steady_clock;
using Num = long double;
using Vector = std::array<Num,3>;
constexpr double G = 6.67430e-11;
constexpr double separation = 1e6;
constexpr double mu = 1e10;
constexpr double orbital_speed = 100.;
constexpr Num pi = 3.14159265358979323846264338327950288L;
constexpr double period = double(2*pi*separation/orbital_speed);
constexpr auto columns = "time_s,id,mass_kg,x_m,y_m,z_m,vx_m_s,vy_m_s,vz_m_s";

void require(bool ok, const std::string& message) {
    if (!ok) throw std::invalid_argument(message);
}

struct Options {
    std::string fixture = "disk";
    std::string backend = "reference";
    unsigned threads = 1;
    unsigned bodies = 64, steps = 32, warmup = 4, every = 1, seed = 42, periods = 0;
    double dt = .05;
    bool verify = false;
    bool compare = false;
    bool global_step = false;
    Path input, json, csv;
};

template<class T> T parse(std::string_view s) {
    T value{};
    const auto r=std::from_chars(s.data(),s.data()+s.size(),value);
    require(r.ec==std::errc{} && r.ptr==s.data()+s.size() && std::isfinite(value),
            "Expected a finite numeric value");
    return value;
}

Options arguments(const std::vector<Path>& args) {
    Options opt;
    std::set<std::string> used;
    for (size_t i=0;i<args.size();++i) {
        const auto key=args[i].u8string();
        require(used.insert(key).second,"Duplicate option "+key);
        if (key=="--verify") { opt.verify=true; continue; }
        if (key=="--compare") { opt.compare=true; continue; }
        if (key=="--global-step") { opt.global_step=true; continue; }
        require(++i<args.size(),"Missing value for "+key);
        const auto& value=args[i];
        if (key=="--json") opt.json=value;
        else if (key=="--csv") opt.csv=value;
        else if (key=="--input") opt.input=value;
        else if (key=="--fixture") opt.fixture=value.u8string();
        else if (key=="--backend") opt.backend=value.u8string();
        else if (key=="--threads") opt.threads=parse<unsigned>(value.u8string());
        else if (key=="--bodies") opt.bodies=parse<unsigned>(value.u8string());
        else if (key=="--steps") opt.steps=parse<unsigned>(value.u8string());
        else if (key=="--warmup") opt.warmup=parse<unsigned>(value.u8string());
        else if (key=="--seed") opt.seed=parse<unsigned>(value.u8string());
        else if (key=="--dt") opt.dt=parse<double>(value.u8string());
        else if (key=="--sample-every") opt.every=parse<unsigned>(value.u8string());
        else if (key=="--periods") opt.periods=parse<unsigned>(value.u8string());
        else throw std::invalid_argument("Unknown option "+key);
        require(!value.empty(),"Empty option "+key);
    }
    require(opt.backend=="reference" || opt.backend=="direct" || opt.backend=="opencl" || opt.backend=="cuda",
            "Choose --backend reference, direct, opencl or cuda");
    require(!opt.compare || opt.backend!="reference","--compare requires an accelerated backend");
    if (!opt.input.empty()) {
        require(!used.count("--bodies") && !used.count("--fixture") && !used.count("--periods"),
                "CSV input cannot be combined with generated initial conditions");
        opt.fixture="csv";
    } else {
        if (opt.fixture=="binary" || used.count("--periods")) {
            require(!used.count("--bodies") || opt.bodies==2,"Binary requires two bodies");
            opt.bodies=2;
        }
        if (opt.bodies==2 && !used.count("--fixture")) opt.fixture="binary";
        require((opt.bodies==2 && opt.fixture=="binary") ||
                (opt.bodies>=3 && opt.bodies<=1000 && (opt.fixture=="ring" || opt.fixture=="disk")),
                "Choose binary (2), ring or disk (3 to 1000 bodies)");
    }
    // In a symmetric ring the primary's true acceleration is zero. PRS23
    // may derive vanishing time scales from the roundoff residual there.
    if (opt.fixture=="ring") opt.global_step=true;
    require(!used.count("--seed") || opt.fixture=="disk","Only disk uses a seed");
    if (used.count("--periods")) {
        require(!used.count("--dt") && opt.periods>0 && opt.periods<=10000,
                "Choose --dt or --periods (1 to 10000)");
        if (!used.count("--steps")) opt.steps=16*opt.periods;
        require(opt.steps>=4*opt.periods,"Expected at least four intervals per binary period");
        opt.dt=period*opt.periods/opt.steps;
    }
    require(opt.steps && opt.steps<=1000000 && opt.every && opt.warmup<=10000 &&
            opt.dt>0 && std::isfinite(opt.dt*std::max(opt.steps,opt.warmup)),
            "Invalid step count, warmup, output stride or time interval");
    return opt;
}

struct Sum {
    Num total{}, residual{};
    void add(Num x) {
        const Num t=total+x;
        residual+=std::abs(total)>=std::abs(x)?(total-t)+x:(x-t)+total;
        total=t;
    }
    Num value() const { return total+residual; }
};

struct VectorSum {
    std::array<Sum,3> s{};
    void add(const Vector& v,Num m) {
        for (int j=0;j<3;++j) s[j].add(m*v[j]);
    }
    Vector value(Num factor=1.) const {
        return {s[0].value()*factor,s[1].value()*factor,s[2].value()*factor};
    }
};

Vector difference(const Vector& a,const Vector& b) {
    return {a[0]-b[0],a[1]-b[1],a[2]-b[2]};
}
Num norm(const Vector& v) { return std::hypot(v[0],v[1],v[2]); }
Vector cross(const Vector& a,const Vector& b) {
    return {a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]};
}
Vector column(const Row& v,int j) { return {v[j],v[j+1],v[j+2]}; }
Vector wide(const Vec3& v) { return {v[0],v[1],v[2]}; }

struct Initial {
    double epoch{};
    std::vector<BodySpec> bodies;
    void append(const std::string& id,double mass,Vec3 r,Vec3 v) {
        require(mass>0 && std::isfinite(mass),"All gravitational masses must be positive and finite");
        BodySpec b;
        b.id=id;
        b.position_m=r;
        b.velocity_m_s=v;
        b.gravity_mass_kg=b.inertial_mass_kg=mass;
        bodies.push_back(std::move(b));
    }
};

Initial generate(const Options& opt) {
    Initial initial;
    if (opt.fixture=="binary") {
        initial.append("a",mu/(2*G),{-.5*separation,0.,0.},{0.,-.5*orbital_speed,0.});
        initial.append("b",mu/(2*G),{.5*separation,0.,0.},{0.,.5*orbital_speed,0.});
        return initial;
    }
    const unsigned count=opt.bodies-1;
    const bool ring=opt.fixture=="ring";
    std::mt19937 engine(opt.seed);
    auto uniform=[&] { return double(engine())/4294967296.; };
    const double primary=mu/G;
    initial.append("primary",primary,{},{});
    // Regular polygon with the centripetal contribution of all other
    // satellites included. Keep the central particle live in both fixtures.
    Sum ring_factor;
    if (ring)
        for (unsigned j=1;j<count;++j) ring_factor.add(.25L/std::sin(pi*j/count));
    Sum total;
    VectorSum first,momentum;
    total.add(primary);
    for (unsigned j=0;j<count;++j) {
        const double ratio=ring ? 1e-10 : 1e-10*(.5+uniform());
        const double radius=ring ? separation : separation*(1.+double(j)/count);
        const double angle=double(2*pi)*(ring?double(j)/count:uniform());
        const double inclination=ring?0.:.1*(uniform()-.5);
        const double speed=std::sqrt(mu/radius*(1.+ratio*(ring?double(ring_factor.value()):1.)));
        const double c=std::cos(angle),s=std::sin(angle),ci=std::cos(inclination),si=std::sin(inclination);
        const Vec3 p{radius*c,radius*s*ci,radius*s*si};
        const Vec3 v{-speed*s,speed*c*ci,speed*c*si};
        const double mass=primary*ratio;
        initial.append("b"+std::to_string(j+1),mass,p,v);
        first.add(wide(p),mass);
        momentum.add(wide(v),mass);
        total.add(mass);
    }
    const auto center=first.value(1/total.value()), drift=momentum.value(1/total.value());
    for (auto& b:initial.bodies) {
        for (int j=0;j<3;++j) {
            b.position_m[j]-=double(center[j]);
            b.velocity_m_s[j]-=double(drift[j]);
        }
    }
    return initial;
}

Initial load_csv(const Path& path) {
    require(std::filesystem::is_regular_file(path) && std::filesystem::file_size(path)<=1024*1024,
            "Input must be a regular CSV file at most 1 MiB");
    std::ifstream file(path);
    Initial out;
    std::string line;
    require(bool(std::getline(file,line)),"Missing CSV header");
    if (!line.empty() && line.back()=='\r') line.pop_back();
    require(line==columns,"Unexpected CSV column order");
    std::set<std::string> names;
    while (std::getline(file,line)) {
        if (!line.empty() && line.back()=='\r') line.pop_back();
        if (line.empty()) continue;
        require(out.bodies.size()<1000,"At most 1000 rows per initial snapshot");
        std::array<std::string_view,9> fields;
        size_t pos=0;
        for (size_t i=0;i<fields.size();++i) {
            const auto comma=line.find(',',pos);
            require((comma==std::string::npos)==(i+1==fields.size()),"Expected exactly nine CSV fields");
            fields[i]=std::string_view(line).substr(pos,comma-pos);
            pos=comma+1;
        }
        auto number=[&](size_t i){return parse<double>(fields[i]);};
        const double epoch=number(0);
        if (out.bodies.empty()) out.epoch=epoch;
        require(epoch>=0 && epoch==out.epoch,"All rows must use one nonnegative epoch");
        const std::string id(fields[1]);
        require(!id.empty() && id.size()<=96 && id.front()!='-' &&
                id.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")==std::string::npos &&
                names.insert(id).second,"Invalid or duplicate CSV ID");
        out.append(id,number(2),{number(3),number(4),number(5)},{number(6),number(7),number(8)});
    }
    require(file.eof() && out.bodies.size()>=2,"Expected at least two complete initial rows");
    return out;
}


struct Invariants {
    Num mass{},energy{},kinetic{},potential{},mean_r2{},min_separation{};
    Vector center{},momentum{},angular{};
};

Invariants measure(const State& state) {
    const auto& rows=state.rows;
    require(rows.size()==state.mass_kg.size() && rows.size()>=2,"Bad state shape");
    Sum mass,kinetic,potential,r2;
    VectorSum weighted_position,momentum,angular;
    for (size_t i=0;i<rows.size();++i) {
        const Num m=state.mass_kg[i];
        mass.add(m);
        weighted_position.add(column(rows[i],0),m);
        momentum.add(column(rows[i],3),m);
    }
    Invariants result;
    result.mass=mass.value();
    result.center=weighted_position.value(1/result.mass);
    result.momentum=momentum.value();
    const auto drift=momentum.value(1/result.mass);
    Num nearest=std::numeric_limits<Num>::infinity();
    for (size_t i=0;i<rows.size();++i) {
        const Num m=state.mass_kg[i];
        const auto p=column(rows[i],0);
        const auto r=difference(p,result.center);
        const auto v=difference(column(rows[i],3),drift);
        for (int j=0;j<3;++j) {
            kinetic.add(.5L*m*v[j]*v[j]);
            r2.add(m*r[j]*r[j]);
        }
        angular.add(cross(r,v),m);
        for (size_t j=0;j<i;++j) {
            const auto d=difference(p,column(rows[j],0));
            const Num distance=std::sqrt(d[0]*d[0]+d[1]*d[1]+d[2]*d[2]);
            if (!(distance>0 && std::isfinite(distance)))
                throw std::runtime_error("Coincident or non-finite gravitational sources");
            nearest=std::min(nearest,distance);
            potential.add(-Num(G)*m*state.mass_kg[j]/distance);
        }
    }
    result.angular=angular.value();
    result.kinetic=kinetic.value();
    result.potential=potential.value();
    result.energy=result.kinetic+result.potential;
    result.mean_r2=r2.value()/result.mass;
    result.min_separation=nearest;
    require(std::isfinite(result.mass) && result.mass>0 && std::isfinite(result.energy) &&
            std::isfinite(result.mean_r2) && result.mean_r2>0 &&
            std::isfinite(norm(result.center)) && std::isfinite(norm(result.momentum)) &&
            std::isfinite(norm(result.angular)), "Unrepresentable conservation diagnostic");
    return result;
}

struct Scales {
    Num energy,linear,angular,length;
    explicit Scales(const Invariants& ref) {
        length=std::sqrt(ref.mean_r2);
        energy=ref.kinetic+std::abs(ref.potential);
        linear=std::sqrt(ref.mass*energy);
        angular=length*linear;
        for (Num s:{length,energy,linear,angular})
            require(s>0 && std::isfinite(s),"Unrepresentable normalization scale");
    }
};

struct Error {
    Num energy{},linear{},angular{},com{},com_m{},binary_r{},binary_v{};
    bool analytic=false;
    void include(const Error& e) {
        analytic=e.analytic;
        energy=std::max(energy,e.energy);
        linear=std::max(linear,e.linear);
        angular=std::max(angular,e.angular);
        com=std::max(com,e.com);
        com_m=std::max(com_m,e.com_m);
        binary_r=std::max(binary_r,e.binary_r);
        binary_v=std::max(binary_v,e.binary_v);
    }
    bool passed() const {
        return std::max({energy,linear,angular,com})<=1.e-9L &&
               binary_r<=separation*1.e-8L && binary_v<=orbital_speed*1.e-8L;
    }
};

Error compare(const Invariants& ref, const Scales& scales, const Invariants& now,
              const State& state, double epoch, bool binary) {
    Error e;
    const Num dt=Num(state.time_s)-epoch;
    auto drift=difference(now.center,ref.center);
    for (int j=0;j<3;++j) drift[j]-=dt*(ref.momentum[j]/ref.mass);
    e.com_m=norm(drift);
    e.com=e.com_m/scales.length;
    e.energy=std::abs(now.energy-ref.energy)/scales.energy;
    e.linear=norm(difference(now.momentum,ref.momentum))/scales.linear;
    e.angular=norm(difference(now.angular,ref.angular))/scales.angular;
    if (binary) {
        e.analytic=true;
        const Num angle=dt*orbital_speed/separation;
        const Num c=std::cos(angle),s=std::sin(angle);
        for (size_t i=0;i<2;++i) {
            const Num sign=i?.5L:-.5L;
            const Vector p{sign*separation*c,sign*separation*s,0.};
            const Vector v{-sign*orbital_speed*s,sign*orbital_speed*c,0.};
            e.binary_r=std::max(e.binary_r,norm(difference(column(state.rows[i],0),p)));
            e.binary_v=std::max(e.binary_v,norm(difference(column(state.rows[i],3),v)));
        }
    }
    for (Num x:{e.com_m,e.com,e.energy,e.linear,e.angular,e.binary_r,e.binary_v})
        require(std::isfinite(x),"Non-finite relative error");
    return e;
}

std::ostream& operator<<(std::ostream& out,const Error& error) {
    out<<"{\"energy_relative\":"<<error.energy
       <<",\"linear_momentum_normalized\":"<<error.linear
       <<",\"angular_momentum_normalized\":"<<error.angular
       <<",\"com_normalized\":"<<error.com
       <<",\"com_m\":"<<error.com_m;
    if (error.analytic)
        out<<",\"binary_position_m\":"<<error.binary_r
           <<",\"binary_velocity_m_s\":"<<error.binary_v;
    return out<<'}';
}

std::ostream& operator<<(std::ostream& out,const Vector& v) {
    return out<<'['<<v[0]<<','<<v[1]<<','<<v[2]<<']';
}

struct Sample {
    unsigned step;
    double time;
    Invariants observables;
    Error error;
};

struct Report {
    std::vector<Sample> samples;
    std::vector<double> times;
    GravityInfo gravity;
    Num reference_position{},reference_velocity{},reference_m{},reference_m_s{};
    bool reference_exact=true;
    Error maximum;
    Num min_separation=std::numeric_limits<Num>::infinity();
    double elapsed_ms{}, total_ms{};
    bool passed() const {
        return maximum.passed() && reference_position<=1.e-8L && reference_velocity<=1.e-8L;
    }
};

void write_rows(std::ostream& out,const State& state) {
    for (size_t i=0;i<state.rows.size();++i) {
        out<<state.time_s<<','<<state.ids[i]<<','<<state.mass_kg[i];
        for (double x:state.rows[i]) out<<','<<x;
        out<<'\n';
    }
}

void write_report(std::ostream& out,const Initial& initial,const Options& opt,const Report& report,bool full) {
    const auto& base=report.samples.front().observables;
    const Scales scale(base);
    auto timings=report.times;
    std::sort(timings.begin(),timings.end());
    const auto quantile=[&](size_t p) {return timings[(timings.size()*p+99)/100-1];};
    std::string device=report.gravity.device;
    for (char& ch:device) if (static_cast<unsigned char>(ch)<32 || static_cast<unsigned char>(ch)>126) ch='?';
    out<<std::setprecision(std::numeric_limits<Num>::max_digits10)
       <<"{\n\"schema\":\"orbit.nbody.v1\","
       <<"\n\"build\":{\"engine\":\""<<SCI_ENGINE<<"\",\"rebound\":\""<<SCI_REBOUND
       <<"\",\"compiler\":\""<<SCI_COMPILER<<"\",\"system\":\""<<SCI_SYSTEM
       <<"\",\"arch\":\""<<SCI_ARCH<<"\",\"config\":\""<<SCI_CONFIG
       <<"\",\"diagnostic_mantissa_bits\":"<<std::numeric_limits<Num>::digits
       <<",\"ias15_source_sha256\":\""<<SCI_IAS_SHA<<"\",\"gravity_source_sha256\":\""<<SCI_GRAVITY_SHA
       <<"\",\"kernel_source_sha256\":\""<<SCI_KERNEL_SHA
       <<"\",\"direct_source_sha256\":\""<<SCI_DIRECT_SHA<<"\",\"opencl_source_sha256\":\""<<SCI_OPENCL_SHA
       <<"\",\"cuda_source_sha256\":\""<<SCI_CUDA_SHA<<"\"},"
       <<"\n\"simulation\":{\"fixture\":\""<<opt.fixture<<"\",\"fixture_version\":1,\"seed\":";
    if (opt.fixture=="disk") out<<opt.seed;
    else out<<"null";
    out<<",\"units\":\"SI\",\"frame\":\"inertial\",\"bodies\":"<<initial.bodies.size()
       <<",\"pairs\":"<<initial.bodies.size()*(initial.bodies.size()-1)/2
       <<",\"gravity\":\"mutual\",\"test_particles\":0,\"contacts\":false,\"softening_m\":0"
       <<",\"backend\":\""<<opt.backend<<"\",\"implementation\":\""<<report.gravity.implementation<<"\""
       <<",\"device\":"<<std::quoted(device)<<",\"threads_requested\":"<<opt.threads
       <<",\"threads\":"<<report.gravity.threads
       <<",\"G_m3_kg_s2\":"<<G<<",\"integrator\":\"IAS15\",\"adaptive_mode\":\""<<(opt.global_step?"GLOBAL":SCI_MODE)
       <<"\",\"epsilon\":"<<SCI_EPSILON<<",\"initial_time_s\":"<<initial.epoch
       <<",\"final_time_s\":"<<report.samples.back().time<<",\"steps\":"<<opt.steps
       <<",\"warmup\":"<<opt.warmup<<",\"sample_every\":"<<opt.every<<",\"dt_s\":"<<opt.dt
       <<",\"window_s\":"<<std::max(30.,opt.dt*2)<<",\"periods_requested\":"<<opt.periods
       <<",\"realtime_factor\":";
    if (report.total_ms>0.) out<<1000.L*(report.samples.back().time-initial.epoch)/report.total_ms;
    else out<<"null";
    out<<"},\n\"timing_ms\":{\"scope\":\"World::advance_to\",\"count\":"<<opt.steps
       <<",\"over_50_ms\":"<<std::count_if(timings.begin(),timings.end(),[](double t){return t>50.;})
       <<",\"mean\":"<<report.total_ms/opt.steps<<",\"p50\":"<<quantile(50)
       <<",\"p95\":"<<quantile(95)<<",\"p99\":"<<quantile(99)<<",\"max\":"<<timings.back()
       <<",\"total\":"<<report.total_ms<<",\"loop_including_samples\":"<<report.elapsed_ms<<"},"
       <<"\n\"normalization\":{\"energy_J\":"<<scale.energy<<",\"linear_kg_m_s\":"<<scale.linear
       <<",\"angular_kg_m2_s\":"<<scale.angular<<",\"com_m\":"<<scale.length<<"},"
       <<"\n\"minimum_sampled_separation_m\":"<<report.min_separation
       <<",\n\"maximum_error\":"<<report.maximum
       <<",\n\"verification\":{\"requested\":"<<(opt.verify?"true":"false")
       <<",\"binary_analytic\":"<<(opt.fixture=="binary"?"true":"false")
       <<",\"conservation_limit\":1e-9,\"binary_relative_limit\":1e-8,\"passed\":"
       <<(report.passed()?"true":"false")<<"}";
    if (opt.compare) {
        out<<",\n\"reference_comparison\":{\"sampled_states_equal\":"<<(report.reference_exact?"true":"false")
           <<",\"max_position_m\":"<<report.reference_m<<",\"max_velocity_m_s\":"<<report.reference_m_s
           <<",\"position_normalized\":"<<report.reference_position
           <<",\"velocity_normalized\":"<<report.reference_velocity
           <<",\"limit\":1e-8}";
    }
    if (!full) {
        out<<"\n}\n";
        return;
    }
    out<<",\n\"advance_ms\":[";
    for (size_t i=0;i<report.times.size();++i) out<<(i?",":"")<<report.times[i];
    out<<"],\n\"initial_conditions\":[";
    for (size_t i=0;i<initial.bodies.size();++i) {
        const auto& b=initial.bodies[i];
        out<<(i?",":"")<<"\n{\"id\":\""<<b.id<<"\",\"mass_kg\":"<<b.gravity_mass_kg
           <<",\"position_m\":"<<wide(b.position_m)<<",\"velocity_m_s\":"<<wide(b.velocity_m_s)<<'}';
    }
    out<<"],\n\"samples\":[";
    for (const auto& sample:report.samples) {
        const auto& m=sample.observables;
        out<<(sample.step?",":"")<<"\n{\"step\":"<<sample.step<<",\"time_s\":"<<sample.time
           <<",\"kinetic_J\":"<<m.kinetic<<",\"potential_J\":"<<m.potential<<",\"energy_J\":"<<m.energy
           <<",\"momentum_kg_m_s\":"<<m.momentum<<",\"angular_kg_m2_s\":"<<m.angular
           <<",\"com_m\":"<<m.center<<",\"minimum_separation_m\":"<<m.min_separation
           <<",\"error\":"<<sample.error<<'}';
    }
    out<<"]\n}\n";
}


double elapsed(Clock::time_point from) {
    return std::chrono::duration<double,std::milli>(Clock::now()-from).count();
}

Report run(const Initial& initial,const Options& opt,std::ostream* csv) {
    WorldSpec spec;
    spec.mode=Mode::NBody;
    if (opt.backend=="direct") spec.gravity_backend=GravityBackend::Direct;
    if (opt.backend=="opencl") spec.gravity_backend=GravityBackend::OpenCL;
    if (opt.backend=="cuda") spec.gravity_backend=GravityBackend::CUDA;
    spec.gravity_threads=opt.threads;
    if (opt.global_step) spec.ias15_step=Ias15Step::Global;
    spec.contacts=false;
    spec.initial_time_s=initial.epoch;
    spec.window_s=std::max(30.,opt.dt*2);
    const auto target=[&](unsigned i){ return initial.epoch+opt.dt*i; };
    require(std::isfinite(spec.window_s) && std::isfinite(target(std::max(opt.steps,opt.warmup))) &&
            target(1)>initial.epoch,"Unrepresentable times");
    Report report;
    report.gravity=gravity_info(spec,initial.bodies.size());
    std::vector<std::vector<Row>> comparison;
    if (opt.compare) {
        const size_t snapshots=1+(opt.steps-1)/opt.every;
        require(snapshots*initial.bodies.size()<=1000000,"Increase --sample-every for comparison");
        comparison.reserve(snapshots);
    }
    World world(spec,initial.bodies);
    report.times.reserve(opt.steps);
    const State baseline=world.state();
    const Invariants reference=measure(baseline);
    const Scales scales(reference);
    const auto sample=[&](unsigned step,const State& state,const Invariants& metrics) {
        const auto delta=compare(reference,scales,metrics,state,initial.epoch,opt.fixture=="binary");
        report.samples.push_back({step,state.time_s,metrics,delta});
        report.maximum.include(delta);
        report.min_separation=std::min(report.min_separation,metrics.min_separation);
        if (opt.compare && step) comparison.push_back(state.rows);
        if (csv) write_rows(*csv,state);
    };
    sample(0,baseline,reference);
    if (opt.warmup) {
        // A separate world warms the executable, allocator and libraries.
        // Warmup never advances or changes the measured initial conditions.
        World practice(spec,initial.bodies);
        for (unsigned i=1;i<=opt.warmup;++i) practice.advance_to(target(i));
    }
    const auto start=Clock::now();
    for (unsigned i=1;i<=opt.steps;++i) {
        const double time=target(i);
        require(time>world.time_s(),"Requested stop below clock resolution");
        const auto before=Clock::now();
        const auto result=world.advance_to(time);
        const auto ms=elapsed(before);
        report.times.push_back(ms);
        report.total_ms+=ms;
        require(result.time_s==time && !result.coverage_end,"Short integration");
        if (i%opt.every==0 || i==opt.steps) {
            const auto state=world.state();
            require(state.ids==baseline.ids && state.mass_kg==baseline.mass_kg,
                    "Roster or mass changed in a closed experiment");
            sample(i,state,measure(state));
        }
    }
    if (csv) csv->flush();
    report.elapsed_ms=elapsed(start);
    if (opt.compare) {
        // Run the untimed reference only after all measured windows.
        spec.gravity_backend=GravityBackend::Reference;
        spec.gravity_threads=1;
        World oracle(spec,initial.bodies);
        size_t snapshot=0;
        for (unsigned i=1;i<=opt.steps;++i) {
            oracle.advance_to(target(i));
            if (i%opt.every && i!=opt.steps) continue;
            const auto expected=oracle.state();
            const auto& actual=comparison.at(snapshot++);
            report.reference_exact &= actual==expected.rows;
            for (size_t j=0;j<actual.size();++j) {
                const auto& row=expected.rows.at(j);
                const Num dr=norm(difference(column(actual[j],0),column(row,0)));
                const Num dv=norm(difference(column(actual[j],3),column(row,3)));
                report.reference_m=std::max(report.reference_m,dr);
                report.reference_m_s=std::max(report.reference_m_s,dv);
                report.reference_position=std::max(report.reference_position,dr/scales.length);
                report.reference_velocity=std::max(report.reference_velocity,dv*reference.mass/scales.linear);
            }
        }
    }
    return report;
}

std::ofstream output_file(const Path& path) {
    require(!std::filesystem::exists(path) && !std::filesystem::is_symlink(path),
            "Output path already exists, choose a new file");
    std::ofstream stream;
    stream.exceptions(std::ios::badbit|std::ios::failbit);
    stream.imbue(std::locale::classic());
    stream.open(path,std::ios::binary);
    stream<<std::setprecision(std::numeric_limits<double>::max_digits10);
    return stream;
}

int execute(const std::vector<Path>& args) {
    if (args.size()==1 && (args[0]=="--help" || args[0]=="-h")) {
        std::cout<<"orbit_nbody [--fixture disk|ring|binary] [--bodies N] [--seed N] [--global-step]\n"
                 <<"            [--dt SECONDS | --periods COUNT] [--steps N] [--warmup N]\n"
                 <<"            [--backend reference|direct|opencl|cuda] [--threads N] [--compare]\n"
                 <<"            [--sample-every N] [--verify] [--csv NEW_PATH] [--json NEW_PATH]\n"
                 <<"            [--input INITIAL_CSV]  (instead of a generated system)\n"
                 <<"Defaults: disk, 64 bodies, seed 42, dt 0.05 s, 32 calls, 4 warmup calls, stride 1.\n"
                 <<"CSV header: "<<columns<<"\n";
        return 0;
    }
    const auto opt=arguments(args);
    const auto initial=opt.input.empty()?generate(opt):load_csv(opt.input);
    require(opt.json.empty() || (!std::filesystem::exists(opt.json) && !std::filesystem::is_symlink(opt.json)),
            "JSON destination already exists");
    if (!opt.json.empty() && !opt.csv.empty())
        require(std::filesystem::weakly_canonical(opt.json)!=std::filesystem::weakly_canonical(opt.csv),
                "JSON and CSV require separate files");
    std::ofstream csv;
    if (!opt.csv.empty()) {
        csv=output_file(opt.csv);
        csv<<columns<<'\n';
    }
    const auto report=run(initial,opt,csv.is_open()?&csv:nullptr);
    if (csv.is_open()) csv.close();
    if (!opt.json.empty()) {
        auto json=output_file(opt.json);
        write_report(json,initial,opt,report,true);
        json.close();
    }
    std::cout.imbue(std::locale::classic());
    write_report(std::cout,initial,opt,report,opt.json.empty());
    if (!std::cout.flush()) throw std::runtime_error("Cannot write JSON output");
    return opt.verify && !report.passed()?2:0;
}
} // namespace

#ifdef _WIN32
int wmain(int argc,wchar_t** argv) {
#else
int main(int argc,char** argv) {
#endif
    try {
        return execute(std::vector<Path>(argv+1,argv+argc));
    } catch (const std::exception& e) {
        std::cerr<<"orbit_nbody: "<<e.what()<<'\n';
        return 1;
    }
}
