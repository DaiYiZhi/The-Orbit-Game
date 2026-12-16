#include "kernel.hpp"
#include "rotation.hpp"
#include "gravity.hpp"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#include <mutex>
#include <optional>
#include <stdexcept>
#include <type_traits>
#include <signal.h>
#ifdef _WIN32
#include <atomic>
#include <fcntl.h>
#include <io.h>
#include <winsock2.h>
#include <windows.h>
#endif

extern "C" {
#define restrict __restrict__
#include "rebound.h"
#undef restrict
#if defined(_WIN32) && defined(__restrict__)
#undef __restrict__
#endif
#include "input.h"
}
#include "mapped_rail.hpp"
#include "rail_gravity.h"
#include "trajectory.h"

namespace orbit::detail {
namespace {
using Vec = Vec3;
using Sim = reb_simulation;
using Particle = reb_particle;
constexpr double G = 6.67430e-11;

Vec cross(Vec a, Vec b) noexcept {
    return {a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0]};
}

bool unit(Vec& v) noexcept {
    const double n = std::hypot(v[0], v[1], v[2]);
    if (!std::isfinite(n) || n <= 1e-14) return false;
    const double inverse = 1/n;
    for (double& x : v) x *= inverse;
    return true;
}

void read_state(const Particle& p, double* row) noexcept {
    row[0]=p.x; row[1]=p.y; row[2]=p.z;
    row[3]=p.vx; row[4]=p.vy; row[5]=p.vz;
}

bool finite_row(const double* p, size_t count) noexcept {
    return std::all_of(p, p+count, [](double x) { return std::isfinite(x); });
}

// One active interval. Its time law is immutable because IAS15 may retry a
// stage at an earlier epoch. The world stops at changes to the active set.
struct VectorLaw {
    unsigned index;
    int reference, frame;
    bool acceleration;
    double start, duration;
    Vec value, rate, mass;

    double mass_at(double t) const noexcept {
        return mass[0] + t*(mass[1] + t*mass[2]);
    }
    bool valid_mass() const noexcept {
        if (acceleration) return true;
        const auto positive = [this](double t) {
            const double m = mass_at(t);
            return m > 0 && std::isfinite(m);
        };
        if (!positive(0) || !positive(duration)) return false;
        if (mass[2] == 0) return true;
        const double vertex = -0.5*mass[1]/mass[2];
        return !(vertex > 0 && vertex < duration) || positive(vertex);
    }

    bool apply(Sim& sim, const Rail* rail, const RotationWindow* angular, std::size_t rails) const {
        const double t = sim.t >= start+duration ? duration : std::clamp(sim.t-start,0.,duration);
        Vec v;
        for (int j=0; j<3; ++j) v[j] = value[j]+rate[j]*t;
        if (v[0]==0 && v[1]==0 && v[2]==0) return true;
        auto& p = sim.particles[index];
        const double m = acceleration ? 1. : mass_at(t);
        if (!(m>0) || !std::isfinite(m)) return false;
        if (frame==int(Frame::Body)) {
            if (!angular) return false;
            v=rotate_vector(angular->orientation(index+rails,sim.t),v);
            for (double& x:v) x/=m;
        } else if (frame) {
            double local[6];
            const double* ref;
            if (reference >= 0) {
                read_state(sim.particles[reference], local);
                ref = local;
            } else {
                ref = rail->states.data()+6*size_t(-2-reference);
            }
            Vec r{p.x-ref[0], p.y-ref[1], p.z-ref[2]};
            Vec vel{p.vx-ref[3], p.vy-ref[4], p.vz-ref[5]};
            Vec normal = cross(r,vel);
            if (!unit(r) || !unit(normal)) return false;
            Vec a,b,c;
            if (frame == 1) {
                a=r; b=cross(normal,r); c=normal;
                if (!unit(b)) return false;
            } else {
                a=vel; b=normal;
                if (!unit(a)) return false;
                c=cross(a,b);
                if (!unit(c)) return false;
            }
            // Keep the same RTN/VNB normalization and multiplication order
            // for constant single-axis forces as the existing flight solver.
            const double magnitude = std::hypot(v[0],v[1],v[2]);
            if (!(magnitude>0) || !std::isfinite(magnitude)) return false;
            const Vec direction{v[0]/magnitude,v[1]/magnitude,v[2]/magnitude};
            for (int j=0; j<3; ++j)
                v[j]=a[j]*direction[0]+b[j]*direction[1]+c[j]*direction[2];
            if (!unit(v)) return false;
            for (double& x : v) x *= magnitude/m;
        } else {
            for (double& x : v) x /= m;
        }
        p.ax+=v[0]; p.ay+=v[1]; p.az+=v[2];
        return std::isfinite(p.ax) && std::isfinite(p.ay) && std::isfinite(p.az);
    }
};

#ifdef _WIN32
// REBOUND's field reader needs a stdio stream. Only fork and failure recovery
// come here. Regular per-window checkpoint creation stays entirely in RAM.
FILE* recovery_stream(const std::vector<char>& saved) {
    std::vector<wchar_t> temp(32768);
    const DWORD n=GetTempPathW(static_cast<DWORD>(temp.size()),temp.data());
    if (!n || n>=temp.size()) throw std::runtime_error("Cannot resolve temporary directory");
    static std::atomic<unsigned long long> serial{0};
    const auto prefix=std::wstring(temp.data(),n)+L"orbit-restore-"+std::to_wstring(GetCurrentProcessId())+L"-";
    HANDLE file=INVALID_HANDLE_VALUE;
    for (int attempt=0;attempt<16;++attempt) {
        const auto path=prefix+std::to_wstring(serial.fetch_add(1))+L".tmp";
        file=CreateFileW(path.c_str(),GENERIC_READ|GENERIC_WRITE|DELETE,0,nullptr,CREATE_NEW,
                         FILE_ATTRIBUTE_TEMPORARY|FILE_FLAG_DELETE_ON_CLOSE,nullptr);
        if (file!=INVALID_HANDLE_VALUE || GetLastError()!=ERROR_FILE_EXISTS) break;
    }
    if (file==INVALID_HANDLE_VALUE) throw std::runtime_error("Cannot create temporary checkpoint stream");
    const int fd=_open_osfhandle(reinterpret_cast<intptr_t>(file),_O_BINARY|_O_RDWR|_O_NOINHERIT);
    if (fd<0) {
        CloseHandle(file);
        throw std::runtime_error("Cannot attach checkpoint descriptor");
    }
    FILE* stream=_fdopen(fd,"w+b");
    if (!stream) {
        _close(fd);
        throw std::runtime_error("Cannot attach checkpoint stream");
    }
    if (std::fwrite(saved.data(),1,saved.size(),stream)!=saved.size() ||
        std::fflush(stream)!=0 || std::fseek(stream,0,SEEK_SET)!=0) {
        std::fclose(stream);
        throw std::runtime_error("Cannot prepare checkpoint stream");
    }
    return stream;
}
#endif

void restore_simulation(Sim& sim, const std::vector<char>& saved) {
    // Only internal checkpoints enter this reader. In particular these bytes
    // never come from a public file-deserialization API or an untrusted peer.
#ifdef _WIN32
    FILE* stream=recovery_stream(saved);
#else
    FILE* stream=fmemopen(const_cast<char*>(saved.data()),saved.size(),"rb");
    if (!stream) throw std::runtime_error("Unable to open an in-memory REBOUND checkpoint");
#endif
    auto warnings=REB_SIMULATION_BINARY_WARNING_NONE;
    reb_input_fields(&sim,stream,&warnings);
    const bool failed=ferror(stream)!=0;
    if (fclose(stream) || warnings!=REB_SIMULATION_BINARY_WARNING_NONE || failed)
        throw std::runtime_error("REBOUND rejected the checkpoint");
}

void validate_body(const BodySpec& body, bool rail) {
    if (!finite_row(body.position_m.data(),3) || !finite_row(body.velocity_m_s.data(),3) ||
        !std::isfinite(body.gravity_mass_kg) || body.gravity_mass_kg<0 ||
        !std::isfinite(body.inertial_mass_kg) || body.inertial_mass_kg<=0)
        throw std::invalid_argument("Expected finite state and physical masses");
    if (rail && body.gravity_mass_kg!=0)
        throw std::invalid_argument("The Rail overlay must have zero gravitational mass");
}

// The ordinary vendored entry point installs a process-wide SIGINT handler.
// Serialize these calls and restore the host's handler. Rail uses the same
// IAS15 loop through the thread-local, signal-independent entry point.
int integrate(Sim& sim, double target) {
    if (sim.G==0 && sim.gravity==Sim::REB_GRAVITY_NONE)
        return reb_simulation_integrate_independent(&sim,target);
    static std::mutex guard;
    std::lock_guard<std::mutex> lock(guard);
#ifdef _WIN32
    const auto previous=signal(SIGINT,SIG_IGN);
    if (previous==SIG_ERR) throw std::runtime_error("Cannot read signal disposition");
    const int status=reb_simulation_integrate(&sim,target);
    if (signal(SIGINT,previous)==SIG_ERR) throw std::runtime_error("Cannot restore signal disposition");
#else
    struct sigaction previous{};
    if (sigaction(SIGINT,nullptr,&previous)) throw std::runtime_error("Cannot read signal disposition");
    const int status=reb_simulation_integrate(&sim,target);
    if (sigaction(SIGINT,&previous,nullptr)) throw std::runtime_error("Cannot restore signal disposition");
#endif
    return status;
}

} // namespace

struct Kernel::Impl {
    std::unique_ptr<Sim,decltype(&reb_simulation_free)> sim{nullptr,reb_simulation_free};
    std::unique_ptr<Gravity> direct;
    RailData rail;
    std::vector<VectorLaw> inputs;
    const RotationWindow* angular=nullptr;
    Trajectory window;
    std::optional<Trajectory> pending;
    bool velocity=false;
    const char* failure=nullptr;

    // REB_GRAVITY_NONE clears the acceleration at each IAS15 evaluation.
    // Compute mutual gravity once for the stage, before superposing loads.
    bool accumulate_gravity(Sim& s) noexcept {
        if (s.N!=direct->rows.size()) return false;
        for (unsigned i=0;i<s.N;++i) {
            const auto& p=s.particles[i];
            direct->rows[i]={p.x,p.y,p.z,p.m};
        }
        if (!direct->evaluate(s.G,s.softening*s.softening)) return false;
        for (unsigned i=0;i<s.N;++i) {
            const auto& a=direct->accelerations[i];
            if (!finite_row(a.data(),3)) return false;
            auto& p=s.particles[i];
            p.ax=a[0]; p.ay=a[1]; p.az=a[2];
        }
        return true;
    }

    static void forces(Sim* simulation) noexcept {
        auto& k=*static_cast<Impl*>(simulation->extras);
        if (!k.failure && k.direct && !k.accumulate_gravity(*simulation))
            k.failure="Direct gravity failed: singularity, non-finite state or unavailable accelerator";
        auto* background=k.rail.source.get();
        if (!k.failure && background && (!k.rail.sample_si(simulation->t) ||
            !rail_gravity(simulation->particles,0,simulation->N,*background)))
            k.failure="Invalid Rail gravity or epoch";
        if (!k.failure) {
            try {
                for (const auto& input : k.inputs) {
                    if (!input.apply(*simulation,background,k.angular,k.rail.bodies.size())) {
                        k.failure="Undefined force frame or non-finite acceleration";
                        break;
                    }
                }
            } catch (...) {
                k.failure="Cannot evaluate the body frame at an IAS15 stage";
            }
        }
        if (k.failure) simulation->status=REB_STATUS_USER;
    }

    void propagate(double target, Trajectory& staged) {
        auto& s=*sim;
        if (!s.N) {
            TrajectoryStep empty;
            empty.begin=s.t; empty.end=target; empty.dt=target-s.t;
            staged.steps.push_back(std::move(empty));
            s.t=target;
            return;
        }
        if (reb_simulation_trajectory_begin(&s,Trajectory::observe,&staged))
            throw std::runtime_error("Cannot bind IAS15 trajectory observer");
        struct Binding {
            Sim& s;
            ~Binding() {
                reb_simulation_trajectory_end(&s);
                s.additional_forces=nullptr;
                s.extras=nullptr;
            }
        } binding{s};
        failure=nullptr;
        s.exact_finish_time=1;
        s.extras=this;
        s.additional_forces=forces;
        s.force_is_velocity_dependent=!rail.source || velocity ||
            (!inputs.empty() && s.ri_ias15.adaptive_mode==reb_integrator_ias15::REB_IAS15_GLOBAL);
        const int status=integrate(s,target);
        if (failure) throw std::runtime_error(failure);
        if (staged.error) throw std::runtime_error("Invalid IAS15 trajectory or exceeded single-step buffer");
        if (staged.stopped && status==REB_STATUS_USER) {
            s.status=REB_STATUS_SUCCESS;
            s.dt=staged.resume_dt;
        } else if (status) {
            throw std::runtime_error("REBOUND integration failed with status "+std::to_string(status));
        }
    }

    void read_rail(double t, Row* rows) const {
        if (!rail.source) return;
        if (!rail.sample_si(t)) throw std::invalid_argument("Rail time outside coverage");
        for (size_t i=0;i<rail.bodies.size();++i)
            std::copy_n(rail.source->states.data()+6*i,6,rows[i].begin());
    }
};

Kernel::Kernel(const WorldSpec& spec, const std::vector<BodySpec>& dynamic, double time_s,
               const std::vector<char>& saved) : impl_(std::make_unique<Impl>()) {
    if (!reb_version_str || std::strcmp(reb_version_str,ORBIT_REB_VERSION) ||
        reb_simulation_struct_size()!=sizeof(Sim))
        throw std::runtime_error("REBOUND runtime version or layout differs from the vendored headers");
    if (!std::isfinite(time_s) || !std::isfinite(spec.softening_m) || spec.softening_m<0 ||
        !std::isfinite(spec.softening_m*spec.softening_m))
        throw std::invalid_argument("Invalid epoch or softening");
    if (dynamic.size()>(Trajectory::MAX_BYTES-3*sizeof(TrajectoryStep))/sizeof(std::array<double,42>))
        throw std::invalid_argument("One IAS15 step exceeds the accepted trajectory buffer");
    const bool rail=spec.mode==Mode::Rail;
    impl_->direct=create_gravity(spec,dynamic.size());
    const bool global=spec.ias15_step==Ias15Step::Global;
    if ((rail || !global) && spec.ias15_step!=Ias15Step::Default)
        throw std::invalid_argument("Explicit IAS15 global mode requires an N-body world");
    if (rail) {
        impl_->rail=load_rail(spec);
        if (!impl_->rail.sample_si(time_s)) throw std::invalid_argument("Epoch outside Rail coverage");
    } else if (spec.mode!=Mode::NBody || !spec.rail_path.empty() || !spec.rail_sha256.empty() || spec.origin) {
        throw std::invalid_argument("Unexpected Rail parameters for self-gravitating simulation");
    }
    impl_->sim.reset(reb_simulation_create());
    if (!impl_->sim) throw std::bad_alloc();
    auto& s=*impl_->sim;
    s.save_messages=1;
    const double gravity=rail ? 0. : G;
    if (!saved.empty()) {
        restore_simulation(s,saved);
        if (s.N!=dynamic.size() || s.t!=time_s || s.G!=gravity ||
            s.integrator!=Sim::REB_INTEGRATOR_IAS15 || s.collision!=Sim::REB_COLLISION_NONE ||
            ((rail || impl_->direct) && s.gravity!=Sim::REB_GRAVITY_NONE) ||
            (global && s.ri_ias15.adaptive_mode!=reb_integrator_ias15::REB_IAS15_GLOBAL))
            throw std::invalid_argument("Checkpoint and world disagree");
        for (size_t i=0;i<dynamic.size();++i)
            if (dynamic[i].gravity_mass_kg!=s.particles[i].m)
                throw std::invalid_argument("Checkpoint and body mass disagree");
        return;
    }
    s.t=time_s;
    s.G=gravity;
    s.softening=rail ? 0. : spec.softening_m;
    s.integrator=Sim::REB_INTEGRATOR_IAS15;
    bool prefix=true;
    size_t sources=0;
    for (const auto& body:dynamic) {
        validate_body(body,rail);
        Particle p{};
        p.x=body.position_m[0]; p.y=body.position_m[1]; p.z=body.position_m[2];
        p.vx=body.velocity_m_s[0]; p.vy=body.velocity_m_s[1]; p.vz=body.velocity_m_s[2];
        p.m=body.gravity_mass_kg;
        if (p.m>0) {
            if (sources!=s.N) prefix=false;
            ++sources;
        }
        reb_simulation_add(&s,p);
    }
    if (s.N!=dynamic.size()) throw std::runtime_error("REBOUND refused particles");
    // No mass threshold and no reordering. N_active denotes a contiguous
    // source prefix only when every remaining particle has exactly zero mass.
    if (!sources) {
        s.gravity=Sim::REB_GRAVITY_NONE;
        if (!rail || impl_->rail.source->indices.empty())
            s.ri_ias15.adaptive_mode=reb_integrator_ias15::REB_IAS15_INDIVIDUAL;
    } else if (prefix && sources<s.N) {
        s.N_active=static_cast<int>(sources);
    }
    if (impl_->direct) s.gravity=Sim::REB_GRAVITY_NONE;
    if (global) s.ri_ias15.adaptive_mode=reb_integrator_ias15::REB_IAS15_GLOBAL;
}

Kernel::~Kernel()=default;
Kernel::Kernel(Kernel&&) noexcept=default;
Kernel& Kernel::operator=(Kernel&&) noexcept=default;
double Kernel::time_s() const { return impl_->sim->t; }
const std::vector<BodySpec>& Kernel::rail_bodies() const { return impl_->rail.bodies; }
double Kernel::rail_end() const { return impl_->rail.source ? impl_->rail.end : std::numeric_limits<double>::infinity(); }
double Kernel::rail_start() const { return impl_->rail.start; }
double Kernel::rail_dt() const { return impl_->rail.dt; }
std::string Kernel::rail_digest() const { return impl_->rail.digest; }

void Kernel::configure(const std::vector<std::array<double,16>>& rows, bool reset) {
    auto& s=*impl_->sim;
    std::vector<VectorLaw> inputs;
    inputs.reserve(rows.size());
    bool velocity=false;
    for (const auto& p:rows) {
        if (!finite_row(p.data(),p.size()) || p[0]<0 || p[0]>=s.N || p[1]<-1.-double(rail_bodies().size()) ||
            p[1]>=s.N || p[2]<0 || p[2]>int(Frame::Body) || p[3]<0 || p[3]>1 || p[5]<=0 ||
            !std::isfinite(p[4]+p[5]) || p[4]+p[5]<=p[4] ||
            ((p[2]==1 || p[2]==2) && (p[1]==-1 || p[1]==p[0])) || p[15]!=0)
            throw std::invalid_argument("Invalid interval, index, frame or input mode");
        for (int j=0;j<4;++j) if (std::trunc(p[j])!=p[j])
            throw std::invalid_argument("Non-integral input index");
        VectorLaw input{static_cast<unsigned>(p[0]),static_cast<int>(p[1]),static_cast<int>(p[2]),
                        p[3]!=0,p[4],p[5],{p[6],p[7],p[8]},{p[9],p[10],p[11]},{p[12],p[13],p[14]}};
        if (!input.valid_mass()) throw std::invalid_argument("Inertial mass must remain finite and positive");
        for (int j=0;j<3;++j) if (!std::isfinite(input.value[j]+input.rate[j]*input.duration))
            throw std::invalid_argument("Non-finite endpoint vector");
        velocity |= input.frame!=0;
        inputs.push_back(input);
    }
    if (reset) {
        const auto gravity=s.gravity;
        const auto adaptive=s.ri_ias15.adaptive_mode;
        reb_simulation_reset_integrator(&s);
        s.gravity=gravity;
        s.ri_ias15.adaptive_mode=adaptive;
        s.dt=std::min(std::abs(s.dt),1.);
    }
    impl_->inputs.swap(inputs);
    impl_->velocity=velocity;
}

void Kernel::kick(std::size_t index, Vec3 dv) {
    auto& s=*impl_->sim;
    if (index>=s.N) throw std::invalid_argument("Missing impulse target");
    auto& p=s.particles[index];
    if (!std::isfinite(p.vx+dv[0]) || !std::isfinite(p.vy+dv[1]) || !std::isfinite(p.vz+dv[2]))
        throw std::invalid_argument("Non-finite velocity after impulse");
    p.vx+=dv[0]; p.vy+=dv[1]; p.vz+=dv[2];
}

std::vector<double> Kernel::advance(double target,const RotationWindow* rotation) {
    if (impl_->pending) throw std::logic_error("Uncommitted propagation window");
    auto& s=*impl_->sim;
    const double start=s.t;
    if (!std::isfinite(target-start) || target<=start || target>rail_end())
        throw std::invalid_argument("Invalid propagation target or Rail coverage");
    if (s.N && (!std::isfinite(s.dt) || s.dt<=0 || start+s.dt==start))
        throw std::runtime_error("Cannot advance at the requested time resolution");
    Trajectory staged;
    impl_->angular=rotation;
    try {
        impl_->propagate(target,staged);
    } catch (...) {
        impl_->angular=nullptr;
        throw;
    }
    impl_->angular=nullptr;
    if (!(s.t>start && s.t<=target) || staged.steps.empty() || staged.steps.back().end!=s.t)
        throw std::runtime_error("IAS15 failed to advance within the requested interval");
    std::vector<double> ends;
    ends.reserve(staged.steps.size());
    for (const auto& step:staged.steps) ends.push_back(step.end);
    impl_->pending.emplace(std::move(staged));
    return ends;
}

// A twice-differentiable curve stays within max|a| * h²/8 of its
// chord. Split at IAS15 endpoints and Rail knots, just like the Jolt grid.
// This broad phase may discard only windows with no possible contacts.
bool Kernel::rail_clearance(const std::vector<BodySpec>& bodies,const std::vector<bool>& included) const {
    const auto& rail=impl_->rail;
    const auto fixed=rail.bodies.size();
    const auto count=impl_->sim->N;
    if (!impl_->pending || !rail.source || fixed+count!=bodies.size()) return false;
    if (!included.empty() && included.size()!=bodies.size()) return false;
    const auto length=[](const Vec& a){return std::hypot(a[0],a[1],a[2]);};
    const auto dot=[](Vec a,Vec b){return a[0]*b[0]+a[1]*b[1]+a[2]*b[2];};
    std::vector<double> radii(bodies.size());
    for (size_t i=0;i<bodies.size();++i) {
        if (!included.empty() && !included[i]) continue;
        const auto& body=bodies[i];
        if (body.radius_m==0.) continue;
        double arm=length(body.shape_center_m);
        // The COM for every load lies between the base COM and load position.
        for (const auto& stage:body.mass_stages) {
            for (const auto& center:{stage.center_m,stage.load_position_m}) {
                Vec v{};
                for (int k=0;k<3;++k) v[k]=body.shape_center_m[k]-center[k];
                arm=std::max(arm,length(v));
            }
        }
        radii[i]=(body.radius_m+arm)*1.00001;
    }
    struct Chord {
        size_t slot;
        Vec first,last;
        double radius,acceleration,low,high;
    };
    std::vector<Chord> spans;
    spans.reserve(bodies.size());
    std::vector<double> acceleration(count),padding(count);
    for (const auto& step:impl_->pending->steps) {
        if (step.rows.size()!=count || !(step.end>step.begin && step.dt>0.)) return false;
        const double u=(step.end-step.begin)/step.dt;
        for (size_t i=0;i<count;++i) {
            if (radii[fixed+i]==0.) continue;
            const auto& d=step.rows[i];
            Vec acc{},jump{};
            double magnitude=1.;
            for (int k=0;k<3;++k) {
                // Include any jump between the dense polynomial and its
                // separately stored, compensated endpoint.
                double sum=0.,a=0.;
                for (int j=6;j>=0;--j) {
                    const double b=d[15+3*j+k];
                    a=a*u+std::abs(b);
                    sum=sum*u+b/((j+2.)*(j+3.));
                }
                acc[k]=std::abs(d[6+k])+a*u;
                const double x=d[k]+(((sum*u+d[6+k]/2.)*step.dt*u+d[3+k])*step.dt*u-d[9+k]);
                jump[k]=std::abs(d[9+k])+std::abs(x-d[36+k]);
                magnitude+=std::abs(d[k])+std::abs(d[36+k])+std::abs(d[3+k])*step.dt+
                           acc[k]*step.dt*step.dt;
            }
            acceleration[i]=length(acc);
            padding[i]=2.*length(jump)+1.e-11*magnitude+1.;
            if (!std::isfinite(acceleration[i]+padding[i])) return false;
        }
        for (double t=step.begin;t<step.end;) {
            the_orbit_game_rail::Interval interval;
            if (!rail.source->interval(t,interval)) return false;
            const auto knot=rail.start+interval.left*rail.dt;
            const auto end=std::min(step.end,knot+interval.h);
            if (!(end>t)) return false;
            const double factor=(end-t)*(end-t)/8.;
            spans.clear();
            auto append=[&](size_t i,Vec first,Vec last,double extra,double acc) {
                const double radius=radii[i]+extra;
                const double width=radius+factor*acc;
                const auto low=std::min(first[0],last[0])-width;
                const auto high=std::max(first[0],last[0])+width;
                if (!std::isfinite(low) || !std::isfinite(high) ||
                    !finite_row(first.data(),3) || !finite_row(last.data(),3)) return false;
                spans.push_back({i,first,last,radius,acc,low,high});
                return true;
            };
            for (size_t i=0;i<count;++i) {
                if (radii[fixed+i]==0.) continue;
                Row a{},b{};
                step.sample(i,t,a.data());
                step.sample(i,end,b.data());
                if (!append(fixed+i,{a[0],a[1],a[2]},{b[0],b[1],b[2]},padding[i],acceleration[i])) return false;
            }
            // Evaluate each prescribed surface once per interval for the fleet.
            for (size_t i=0;i<fixed;++i) {
                if (radii[i]==0.) continue;
                Row a{},b{};
                auto q=interval;
                q.u=0.;
                if (!rail.source->selected(q,i,a.data())) return false;
                q.u=1.;
                if (!rail.source->selected(q,i,b.data())) return false;
                Vec first{},last{},curvature{};
                double magnitude=1.;
                for (int k=0;k<3;++k) {
                    double c[4],v;
                    const double h=interval.h;
                    the_orbit_game_rail::coefficients(a[k],b[k],a[k+3],b[k+3],h,c);
                    curvature[k]=(2.*std::abs(c[2])+6.*std::abs(c[3]))*rail.metres/(h*h);
                    the_orbit_game_rail::component(c,interval.u,h,first[k],v);
                    the_orbit_game_rail::component(c,(end-knot)/h,h,last[k],v);
                    first[k]*=rail.metres;
                    last[k]*=rail.metres;
                    for (double value:c) magnitude+=std::abs(value)*rail.metres;
                }
                if (!append(i,first,last,1.e-11*magnitude,length(curvature))) return false;
            }
            // Sweep expanded intervals. Rail surfaces share one kinematic
            // owner and never collide with one another.
            std::sort(spans.begin(),spans.end(),[](const Chord& a,const Chord& b){return a.low<b.low;});
            for (size_t i=0;i<spans.size();++i) {
                const auto& a=spans[i];
                for (size_t j=i+1;j<spans.size() && spans[j].low<=a.high;++j) {
                    const auto& b=spans[j];
                    if (a.slot<fixed && b.slot<fixed) continue;
                    Vec p{},delta{};
                    for (int k=0;k<3;++k) {
                        p[k]=a.first[k]-b.first[k];
                        delta[k]=a.last[k]-b.last[k]-p[k];
                    }
                    const double sq=dot(delta,delta);
                    if (!std::isfinite(sq)) return false;
                    const double f=sq>0. ? std::clamp(-dot(p,delta)/sq,0.,1.) : 0.;
                    for (int k=0;k<3;++k) p[k]+=f*delta[k];
                    const double distance=length(p);
                    const double radius=a.radius+b.radius;
                    if (distance>radius+factor*(a.acceleration+b.acceleration)) continue;
                    if (a.slot<fixed || b.slot<fixed) return false;
                    // Nearby co-orbiting ships share the same polynomial time
                    // basis. Bound their relative curvature before falling back.
                    const auto& x=step.rows[a.slot-fixed];
                    const auto& y=step.rows[b.slot-fixed];
                    Vec relative{};
                    for (int k=0;k<3;++k) {
                        double v=0.;
                        for (int l=6;l>=0;--l)
                            v=v*u+std::abs(x[15+3*l+k]-y[15+3*l+k]);
                        relative[k]=std::abs(x[6+k]-y[6+k])+v*u;
                    }
                    if (!(distance>radius+factor*length(relative))) return false;
                }
            }
            t=end;
        }
    }
    return true;
}

void Kernel::commit() noexcept {
    static_assert(std::is_nothrow_move_assignable_v<Trajectory>);
    if (!impl_->pending) return;
    impl_->window=std::move(*impl_->pending);
    impl_->pending.reset();
}

void Kernel::rollback(const std::vector<char>& saved, const std::vector<std::array<double,16>>& rows) {
    if (saved.empty()) throw std::invalid_argument("Missing solver checkpoint");
    decltype(impl_->sim) fresh(reb_simulation_create(),reb_simulation_free);
    if (!fresh) throw std::bad_alloc();
    fresh->save_messages=1;
    restore_simulation(*fresh,saved);
    const auto& old=*impl_->sim;
    if (fresh->N!=old.N || fresh->G!=old.G || fresh->N_active!=old.N_active ||
        fresh->integrator!=Sim::REB_INTEGRATOR_IAS15 || fresh->collision!=Sim::REB_COLLISION_NONE ||
        ((impl_->rail.source || impl_->direct) && fresh->gravity!=Sim::REB_GRAVITY_NONE))
        throw std::runtime_error("Mismatched solver checkpoint during rollback");
    // The layout is unchanged. Validate and detach the prior input set before
    // switching solvers. Never reset the restored IAS15 history or reopen Rail.
    configure(rows,false);
    impl_->sim.swap(fresh);
    impl_->pending.reset();
    impl_->failure=nullptr;
    if (impl_->rail.source) impl_->rail.source->invalidate();
}

std::vector<Row> Kernel::state() const {
    const auto& s=*impl_->sim;
    const auto fixed=rail_bodies().size();
    std::vector<Row> rows(fixed+s.N);
    impl_->read_rail(s.t,rows.data());
    for (unsigned j=0;j<s.N;++j) read_state(s.particles[j],rows[fixed+j].data());
    return rows;
}

std::vector<Row> Kernel::sample(const std::vector<double>& times) const {
    const auto fixed=rail_bodies().size();
    const auto n=impl_->sim->N;
    const auto width=fixed+n;
    if (width && times.size()>std::vector<Row>().max_size()/width)
        throw std::length_error("Trajectory request too large");
    std::vector<Row> rows(times.size()*width);
    const auto& window=impl_->pending ? *impl_->pending : impl_->window;
    size_t cursor=0;
    for (size_t i=0;i<times.size();++i) {
        const auto t=times[i];
        if (!std::isfinite(t)) throw std::invalid_argument("Non-finite sample time");
        const auto* step=window.locate(t,cursor);
        if (!step || step->rows.size()!=n) throw std::invalid_argument("Sample outside accepted trajectory");
        if (!width) continue;
        auto* row=rows.data()+width*i;
        impl_->read_rail(t,row);
        for (unsigned j=0;j<n;++j) {
            step->sample(j,t,row[fixed+j].data());
            if (!finite_row(row[fixed+j].data(),6)) throw std::runtime_error("Non-finite sample");
        }
    }
    return rows;
}

std::vector<char> Kernel::save() const {
    size_t size=0;
    char* bytes=nullptr;
    reb_simulation_save_to_stream(impl_->sim.get(),&bytes,&size);
    std::unique_ptr<char,decltype(&reb_simulation_output_free_stream)> owner(bytes,reb_simulation_output_free_stream);
    if (!bytes || !size) throw std::runtime_error("Unable to save REBOUND checkpoint");
    return {bytes,bytes+size};
}

} // namespace orbit::detail
