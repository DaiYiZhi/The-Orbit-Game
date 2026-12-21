#include "kernel.hpp"
#include "rotation.hpp"
#include "gravity.hpp"
#include "rail_workers.hpp"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>
#include <optional>
#include <stdexcept>
#include <type_traits>

extern "C" {
#define restrict __restrict__
#include "rebound.h"
#undef restrict
#if defined(_WIN32) && defined(__restrict__)
#undef __restrict__
#endif
#include "integrator_ias15.h"
}
#include "mapped_rail.hpp"
#include "rail_gravity.h"
#include "trajectory.h"
#include "rail_clearance.hpp"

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
    unsigned index, public_index;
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

    bool apply(Sim& sim, const Rail* rail, const RotationWindow* angular, std::size_t rails,double epoch) const {
        const double t = epoch >= start+duration ? duration : std::clamp(epoch-start,0.,duration);
        Vec v;
        for (int j=0; j<3; ++j) v[j] = value[j]+rate[j]*t;
        if (v[0]==0 && v[1]==0 && v[2]==0) return true;
        auto& p = sim.particles[index];
        const double m = acceleration ? 1. : mass_at(t);
        if (!(m>0) || !std::isfinite(m)) return false;
        if (frame==int(Frame::Body)) {
            if (!angular) return false;
            v=rotate_vector(angular->orientation(public_index+rails,epoch),v);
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

void validate_body(const BodySpec& body, bool rail) {
    if (!finite_row(body.position_m.data(),3) || !finite_row(body.velocity_m_s.data(),3) ||
        !std::isfinite(body.gravity_mass_kg) || body.gravity_mass_kg<0 ||
        !std::isfinite(body.inertial_mass_kg) || body.inertial_mass_kg<=0)
        throw std::invalid_argument("Expected finite state and physical masses");
    if (rail && body.gravity_mass_kg!=0)
        throw std::invalid_argument("The Rail overlay must have zero gravitational mass");
}

} // namespace

// Only the accepted state needed by this adapter's IAS15 specialization is
// retained. No pointers, FILEs, particle links, user callbacks, or workspaces.
// Before each trial IAS15 rebuilds the identity map and overwrites x0/v0/a0,
// at, csa0, csb and g. csx/csv, e/b and the retry predictors er/br persist.
struct SolverImage {
    struct Body { Row state; double mass; };
    std::vector<Body> bodies;
    std::vector<double> history;
    double time{}, dt{}, last_dt{}, gravity_constant{}, softening{}, epsilon{}, min_dt{};
    std::uint64_t steps{}, iterations{};
    int active{};
    decltype(Sim::gravity) gravity{};
    decltype(reb_integrator_ias15::adaptive_mode) adaptive{};

    static auto columns(const reb_integrator_ias15& a) {
        std::array<double*,30> result{a.csx,a.csv};
        std::size_t k=2;
        for (const auto* d:{&a.e,&a.b,&a.er,&a.br})
            for (auto* p:{d->p0,d->p1,d->p2,d->p3,d->p4,d->p5,d->p6}) result[k++]=p;
        return result;
    }

    void capture(const Sim& s) {
        const auto& a=s.ri_ias15;
        if (s.integrator!=Sim::REB_INTEGRATOR_IAS15 || s.collision!=Sim::REB_COLLISION_NONE ||
            s.N_var || s.N_odes || (a.N_allocated && a.N_allocated!=3*s.N))
            throw std::logic_error("Unsupported IAS15 snapshot layout");
        time=s.t; dt=s.dt; last_dt=s.dt_last_done; steps=s.steps_done;
        gravity_constant=s.G; softening=s.softening; gravity=s.gravity; active=s.N_active;
        epsilon=a.epsilon; min_dt=a.min_dt; adaptive=a.adaptive_mode; iterations=a.iterations_max_exceeded;
        bodies.resize(s.N);
        for (unsigned i=0;i<s.N;++i) {
            read_state(s.particles[i],bodies[i].state.data());
            bodies[i].mass=s.particles[i].m;
        }
        const auto cols=columns(a);
        const std::size_t n=a.N_allocated;
        history.resize(n*cols.size());
        if (n) for (std::size_t i=0;i<cols.size();++i)
            std::memcpy(history.data()+i*n,cols[i],n*sizeof(double));
    }

    void restore(Sim& s) const {
        if (s.N || s.ri_ias15.N_allocated) throw std::logic_error("Expected fresh solver");
        s.integrator=Sim::REB_INTEGRATOR_IAS15;
        s.t=time; s.dt=dt; s.dt_last_done=last_dt; s.steps_done=steps;
        s.G=gravity_constant; s.softening=softening; s.gravity=gravity;
        for (const auto& b:bodies) {
            Particle p{};
            p.x=b.state[0]; p.y=b.state[1]; p.z=b.state[2];
            p.vx=b.state[3]; p.vy=b.state[4]; p.vz=b.state[5]; p.m=b.mass;
            reb_simulation_add(&s,p);
        }
        if (s.N!=bodies.size()) throw std::runtime_error("Incomplete solver restore");
        s.N_active=active;
        auto& a=s.ri_ias15;
        a.epsilon=epsilon; a.min_dt=min_dt; a.adaptive_mode=adaptive; a.iterations_max_exceeded=iterations;
        if (history.empty()) return;
        reb_integrator_ias15_alloc(&s);
        const auto cols=columns(a);
        const std::size_t n=a.N_allocated;
        if (history.size()!=n*cols.size()) throw std::logic_error("Invalid IAS15 history width");
        for (std::size_t i=0;i<cols.size();++i)
            std::memcpy(cols[i],history.data()+i*n,n*sizeof(double));
    }
};

struct Kernel::Impl {
    SolverImage rollback_image;
    // Only mixed BASIC worlds need translation. Public rows, handles and
    // angular state always retain catalog order. Source order is stable.
    std::vector<unsigned> particle_for_slot;
    unsigned particle(unsigned slot) const noexcept {
        return particle_for_slot.empty() ? slot : particle_for_slot[slot];
    }
    std::unique_ptr<Sim,decltype(&reb_simulation_free)> sim{nullptr,reb_simulation_free};
    std::unique_ptr<Gravity> direct;
    RailData rail;
    std::vector<VectorLaw> inputs;
    const RotationWindow* angular=nullptr;
    Trajectory window;
    std::optional<Trajectory> pending;
    bool velocity=false;
    const char* failure=nullptr;

    struct alignas(64) Range {
        Impl* owner{};
        unsigned first{},last{};
        RailData background;
        std::vector<std::size_t> loads;
        double maxima[3]{};
        bool valid=true;
    };
    std::vector<Range> ranges;
    std::unique_ptr<RailWorkers> workers;
    unsigned thread_limit=1;
    bool independent=true, assignments_dirty=true;

    void prepare_ranges() {
        if (!workers) {
            std::vector<Range> chunks(thread_limit);
            const std::size_t groups=(sim->N+3)/4;
            for (unsigned i=0;i<thread_limit;++i) {
                auto& chunk=chunks[i];
                chunk.owner=this;
                chunk.first=4*(groups*i/thread_limit);
                chunk.last=std::min<std::size_t>(sim->N,4*(groups*(i+1)/thread_limit));
                chunk.background.metres=rail.metres;
                chunk.background.source=std::make_shared<Rail>(*rail.source,rail.source->frame());
                chunk.background.source->eps2=rail.source->eps2;
            }
            ranges.swap(chunks);
            workers=std::make_unique<RailWorkers>(thread_limit);
        }
        if (!assignments_dirty) return;
        for (auto& chunk:ranges) chunk.loads.clear();
        for (std::size_t i=0;i<inputs.size();++i) {
            const auto it=std::lower_bound(ranges.begin(),ranges.end(),inputs[i].index,
                [](const auto& range,unsigned index){return range.last<=index;});
            it->loads.push_back(i);
        }
        assignments_dirty=false;
    }
    static void range_acceleration(void* data,double epoch) noexcept {
        auto& chunk=*static_cast<Range*>(data);
        auto& k=*chunk.owner;
        auto& s=*k.sim;
        for (unsigned i=chunk.first;i<chunk.last;++i) {
            auto& p=s.particles[i];
            p.ax=p.ay=p.az=0.;
        }
        auto& source=*chunk.background.source;
        if (!chunk.valid || !chunk.background.sample_si(epoch) ||
            !rail_gravity(s.particles,chunk.first,chunk.last,source)) {
            chunk.valid=false;
            return;
        }
        try {
            for (auto i:chunk.loads)
                if (!k.inputs[i].apply(s,&source,k.angular,k.rail.bodies.size(),epoch)) {
                    chunk.valid=false;
                    return;
                }
        } catch (...) { chunk.valid=false; }
    }
    static void correct(Sim* s,const reb_ias15_pass* pass,reb_ias15_correct_range fn,double* maxima) noexcept {
        auto& k=*static_cast<Impl*>(s->extras);
        k.workers->run([&](unsigned i) noexcept {
            auto& range=k.ranges[i];
            range.valid=true;
            fn(pass,range.first,range.last,range_acceleration,&range,range.maxima);
        });
        for (const auto& range:k.ranges) {
            if (!range.valid) {
                k.failure="Rail stage failed: invalid epoch, force or acceleration";
                s->status=REB_STATUS_USER;
            }
            for (int i=0;i<3;++i) maxima[i]=std::max(maxima[i],range.maxima[i]);
        }
    }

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
                    if (!input.apply(*simulation,background,k.angular,k.rail.bodies.size(),simulation->t)) {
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

    // Preserve the same accepted-step cap as the dense observer, including
    // every restart and commit boundary. Do not copy 42 doubles per body for
    // an interval that has no contact reader or trajectory sampling client.
    static int endpoint(const Sim* s,const reb_ias15_trajectory_step* input,int phase,void* context) noexcept {
        auto& staged=*static_cast<Trajectory*>(context);
        if (!phase) return 0;
        if (input->count<0 || static_cast<unsigned>(input->count)!=s->N) {
            staged.error=12;
            return 1;
        }
        for (unsigned i=0;i<s->N;++i) {
            const auto& p=s->particles[i];
            if (!std::isfinite(p.x) || !std::isfinite(p.y) || !std::isfinite(p.z) ||
                !std::isfinite(p.vx) || !std::isfinite(p.vy) || !std::isfinite(p.vz)) {
                staged.error=9;
                return 1;
            }
        }
        try {
            auto& step=staged.steps.emplace_back();
            step.begin=input->t;
            step.end=s->t;
            step.dt=input->dt;
        } catch (...) { staged.error=3; return 1; }
        const auto cost=3*sizeof(TrajectoryStep)+sizeof(std::array<double,42>)*s->N;
        staged.bytes+=cost;
        staged.stopped=staged.steps.size()>=Trajectory::MAX_STEPS || cost>staged.max_bytes-staged.bytes;
        staged.resume_dt=s->dt;
        return staged.stopped;
    }

    void propagate(double target, Trajectory& staged,bool retain) {
        auto& s=*sim;
        if (!s.N) {
            TrajectoryStep empty;
            empty.begin=s.t; empty.end=target; empty.dt=target-s.t;
            staged.steps.push_back(std::move(empty));
            s.t=target;
            return;
        }
        if (reb_simulation_trajectory_begin(&s,retain?Trajectory::observe:endpoint,&staged))
            throw std::runtime_error("Cannot bind IAS15 trajectory observer");
        struct Binding {
            Sim& s;
            ~Binding() {
                reb_ias15_set_dispatch(nullptr,nullptr);
                reb_simulation_trajectory_end(&s);
                s.additional_forces=nullptr;
                s.extras=nullptr;
            }
        } binding{s};
        failure=nullptr;
        if (thread_limit>1 && independent) {
            prepare_ranges();
            reb_ias15_set_dispatch(&s,correct);
        }
        s.exact_finish_time=1;
        s.extras=this;
        s.additional_forces=forces;
        s.force_is_velocity_dependent=!rail.source || velocity ||
            (!inputs.empty() && s.ri_ias15.adaptive_mode==reb_integrator_ias15::REB_IAS15_GLOBAL);
        const int status=reb_simulation_integrate_independent(&s,target);
        if (failure) throw std::runtime_error(failure);
        if (staged.error) throw std::runtime_error("Invalid IAS15 trajectory or exceeded single-step buffer");
        if (staged.stopped && status==REB_STATUS_USER) {
            s.status=REB_STATUS_SUCCESS;
            if (s.t<target) s.dt=staged.resume_dt;
        } else if (status) {
            throw std::runtime_error("REBOUND integration failed with status "+std::to_string(status));
        }
    }

    const TrajectoryStep& locate(double t,std::size_t& cursor) const {
        if (!std::isfinite(t)) throw std::invalid_argument("Non-finite sample time");
        const auto& trajectory=pending ? *pending : window;
        const auto* step=trajectory.locate(t,cursor);
        if (!step || step->rows.size()!=sim->N)
            throw std::invalid_argument("Sample outside accepted trajectory");
        return *step;
    }

    template<class Slot>
    void read_sample(double t,std::size_t& cursor,Row* out,std::size_t count,Slot slot) const {
        const auto& step=locate(t,cursor);
        const auto fixed=rail.bodies.size();
        // Both catalog ranges and the contact list are in ascending slot order.
        if (count && slot(0)<fixed && !rail.sample_si(t))
            throw std::invalid_argument("Rail time outside coverage");
        for (std::size_t k=0;k<count;++k) {
            const auto i=slot(k);
            if (i<fixed) std::copy_n(rail.source->states.data()+6*i,6,out[k].begin());
            else {
                step.sample(particle(i-fixed),t,out[k].data());
                if (!finite_row(out[k].data(),6)) throw std::runtime_error("Non-finite sample");
            }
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
               const SolverImage* saved) : impl_(std::make_unique<Impl>()) {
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
        impl_->thread_limit=gravity_info(spec,dynamic.size()).threads;
        if (!impl_->rail.sample_si(time_s)) throw std::invalid_argument("Epoch outside Rail coverage");
    } else if (spec.mode!=Mode::NBody || !spec.rail_path.empty() || !spec.rail_sha256.empty() || spec.origin) {
        throw std::invalid_argument("Unexpected Rail parameters for self-gravitating simulation");
    }
    impl_->sim.reset(reb_simulation_create());
    if (!impl_->sim) throw std::bad_alloc();
    auto& s=*impl_->sim;
    s.save_messages=1;
    const double gravity=rail ? 0. : G;
    std::size_t sources=0;
    bool mixed=false;
    for (std::size_t i=0;i<dynamic.size();++i) {
        validate_body(dynamic[i],rail);
        if (dynamic[i].gravity_mass_kg>0.) {
            if (i!=sources) mixed=true;
            ++sources;
        }
    }
    if (mixed && !impl_->direct) {
        impl_->particle_for_slot.reserve(dynamic.size());
        unsigned source=0, tracer=static_cast<unsigned>(sources);
        for (const auto& body:dynamic)
            impl_->particle_for_slot.push_back(body.gravity_mass_kg>0. ? source++ : tracer++);
    }
    if (saved) {
        saved->restore(s);
        if (s.N!=dynamic.size() || s.t!=time_s || s.G!=gravity ||
            s.integrator!=Sim::REB_INTEGRATOR_IAS15 || s.collision!=Sim::REB_COLLISION_NONE ||
            ((rail || impl_->direct) && s.gravity!=Sim::REB_GRAVITY_NONE) ||
            (global && s.ri_ias15.adaptive_mode!=reb_integrator_ias15::REB_IAS15_GLOBAL))
            throw std::invalid_argument("Checkpoint and world disagree");
        for (size_t i=0;i<dynamic.size();++i)
            if (dynamic[i].gravity_mass_kg!=s.particles[impl_->particle(i)].m)
                throw std::invalid_argument("Checkpoint and body mass disagree");
        return;
    }
    s.t=time_s;
    s.G=gravity;
    s.softening=rail ? 0. : spec.softening_m;
    s.integrator=Sim::REB_INTEGRATOR_IAS15;
    auto append=[&](const BodySpec& body) {
        Particle p{};
        p.x=body.position_m[0]; p.y=body.position_m[1]; p.z=body.position_m[2];
        p.vx=body.velocity_m_s[0]; p.vy=body.velocity_m_s[1]; p.vz=body.velocity_m_s[2];
        p.m=body.gravity_mass_kg;
        reb_simulation_add(&s,p);
    };
    if (impl_->particle_for_slot.empty()) {
        for (const auto& b:dynamic) append(b);
    } else {
        for (const auto& b:dynamic) if (b.gravity_mass_kg>0.) append(b);
        for (const auto& b:dynamic) if (b.gravity_mass_kg==0.) append(b);
    }
    if (s.N!=dynamic.size()) throw std::runtime_error("REBOUND refused particles");
    if (!sources) {
        s.gravity=Sim::REB_GRAVITY_NONE;
        if (!rail || impl_->rail.source->indices.empty())
            s.ri_ias15.adaptive_mode=reb_integrator_ias15::REB_IAS15_INDIVIDUAL;
    } else if ((!mixed || !impl_->direct) && sources<s.N) {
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
        const auto slot=static_cast<unsigned>(p[0]);
        const int ref=p[1]<0 ? static_cast<int>(p[1]) : static_cast<int>(impl_->particle(static_cast<unsigned>(p[1])));
        VectorLaw input{impl_->particle(slot),slot,ref,static_cast<int>(p[2]),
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
    impl_->independent=std::none_of(impl_->inputs.begin(),impl_->inputs.end(),
        [](const auto& law){return law.reference>=0;});
    impl_->assignments_dirty=true;
    impl_->velocity=velocity;
}

void Kernel::kick(std::size_t index, Vec3 dv) {
    auto& s=*impl_->sim;
    if (index>=s.N) throw std::invalid_argument("Missing impulse target");
    auto& p=s.particles[impl_->particle(index)];
    if (!std::isfinite(p.vx+dv[0]) || !std::isfinite(p.vy+dv[1]) || !std::isfinite(p.vz+dv[2]))
        throw std::invalid_argument("Non-finite velocity after impulse");
    p.vx+=dv[0]; p.vy+=dv[1]; p.vz+=dv[2];
}

std::vector<double> Kernel::advance(double target,const RotationWindow* rotation,bool retain) {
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
        impl_->propagate(target,staged,retain);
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

bool Kernel::rail_clearance(const std::vector<BodySpec>& bodies,const std::vector<bool>& included) const {
    if (!impl_->pending || impl_->pending->steps.empty() || !impl_->rail.source ||
        impl_->rail.bodies.size()+impl_->sim->N!=bodies.size()) return false;
    if (!included.empty() && included.size()!=bodies.size()) return false;
    return certified_clear(impl_->rail,impl_->pending->steps,bodies,included,impl_->workers.get());
}

void Kernel::commit() noexcept {
    static_assert(std::is_nothrow_move_assignable_v<Trajectory>);
    if (!impl_->pending) return;
    impl_->window=std::move(*impl_->pending);
    impl_->pending.reset();
}

void Kernel::prepare_rollback() { impl_->rollback_image.capture(*impl_->sim); }

void Kernel::rollback(const std::vector<std::array<double,16>>& rows) {
    decltype(impl_->sim) fresh(reb_simulation_create(),reb_simulation_free);
    if (!fresh) throw std::bad_alloc();
    fresh->save_messages=1;
    impl_->rollback_image.restore(*fresh);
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
    for (unsigned j=0;j<s.N;++j) read_state(s.particles[impl_->particle(j)],rows[fixed+j].data());
    return rows;
}

std::vector<Row> Kernel::sample(const std::vector<double>& times,const std::vector<std::size_t>* slots) const {
    const auto width=slots ? slots->size() : rail_bodies().size()+impl_->sim->N;
    if (width && times.size()>std::vector<Row>().max_size()/width)
        throw std::length_error("Trajectory request too large");
    std::vector<Row> rows(times.size()*width);
    std::size_t cursor=0;
    for (std::size_t i=0;i<times.size();++i) {
        auto* out=width ? rows.data()+width*i : nullptr;
        if (slots) impl_->read_sample(times[i],cursor,out,width,[slots](auto k){return (*slots)[k];});
        else impl_->read_sample(times[i],cursor,out,width,[](auto k){return k;});
    }
    return rows;
}

std::vector<std::vector<Row>> Kernel::sample_epochs(const std::vector<double>& times) const {
    const auto fixed=rail_bodies().size();
    const auto width=fixed+impl_->sim->N;
    std::vector<std::vector<Row>> result;
    result.reserve(times.size());
    std::size_t cursor=0;
    for (std::size_t first=0;first<times.size();) {
        const auto& step=impl_->locate(times[first],cursor);
        auto end=first;
        // Keep the same coefficient row hot across adjacent epochs. Always
        // resolve shared endpoints with locate(), even for reversed queries.
        do {
            auto& rows=result.emplace_back(width);
            impl_->read_rail(times[end],rows.data());
            ++end;
        } while (end<times.size() && &impl_->locate(times[end],cursor)==&step);
        for (unsigned j=0;j<impl_->sim->N;++j) {
            const auto particle=impl_->particle(j);
            const auto read=[&](const TrajectoryStep::Terms* terms) {
                for (auto i=first;i<end;++i) {
                    auto& row=result[i][fixed+j];
                    step.evaluate(particle,times[i],row.data(),terms);
                    if (!finite_row(row.data(),6)) throw std::runtime_error("Non-finite sample");
                }
            };
            if (end-first>=4) {
                const auto terms=step.terms(particle);
                read(&terms);
            } else {
                read(nullptr);
            }
        }
        first=end;
    }
    return result;
}

std::vector<Row> Kernel::sample_ranges(const std::vector<SampleRange>& requests,std::size_t count) const {
    std::vector<Row> rows(count);
    std::size_t cursor=0,offset=0;
    for (const auto& request:requests) {
        impl_->read_sample(request.time_s,cursor,rows.data()+offset,request.count,
                           [&](auto k){return request.first+k;});
        offset+=request.count;
    }
    return rows;
}

std::shared_ptr<const SolverImage> Kernel::save() const {
    auto image=std::make_shared<SolverImage>();
    image->capture(*impl_->sim);
    return image;
}

} // namespace orbit::detail
