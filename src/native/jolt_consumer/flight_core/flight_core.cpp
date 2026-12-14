#include "flight_core.h"
// Vendored REBOUND exposes C99 restrict in its public layout header.
// Match its C compiler qualifier without modifying the vendored source.
#define restrict __restrict__
#include "rebound.h"
#undef restrict
#include <algorithm>
#include <atomic>
#include <new>
#include <memory>
#include <mutex>
#include <chrono>
#include <ctime>
#include <cstdio>
#include "event_queue.h"
#include "work_pool.h"
#include "rail.h"
#include "rail_gravity.h"
#include "plan.h"
#include "display.h"
#include "trajectory.h"
#include "relative_pair.h"


namespace {
std::atomic<uint64_t> context_count{0};
std::atomic<uint64_t> trajectory_handle_count{0};
struct Burn {
    // The owning immutable plan pins the segment even if the slot is revised.
    PlanHandle plan;
    const Segment* segment;
    double start, meters, ignition, cutoff, mass_before;
    int32_t particle;
    Burn(PlanHandle owner,int32_t body,int32_t index,double epoch,double scale)
        :plan(std::move(owner)),segment(&plan->segments[index]),start(epoch),meters(scale),
         ignition(epoch+segment->data.start),cutoff(segment->end_at(epoch)),
         mass_before(plan->before[index]),particle(body) {}
};
struct PreparedBurn {
    double constant_thrust=-1;
    bool fixed_direction=false;
    Vec vector{};
    int direction_error=0;
};
uint64_t wall_ns() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}
struct Timer {
    uint64_t* counter;
    uint64_t start;
    explicit Timer(uint64_t* value):counter(value),start(value ? wall_ns() : 0) {}
    ~Timer() { if (counter) *counter+=wall_ns()-start; }
};
struct ReboundAPI {
    decltype(&reb_simulation_create) create = nullptr;
    decltype(&reb_simulation_copy_with_messages) copy = nullptr;
    decltype(&reb_simulation_free) free = nullptr;
    decltype(&reb_simulation_save_to_stream) save = nullptr;
    decltype(&reb_simulation_output_free_stream) release = nullptr;
    decltype(&reb_simulation_free_pointers) clear = nullptr;
    decltype(&reb_simulation_init) init = nullptr;
    void (*read)(reb_simulation*, FILE*, reb_simulation_binary_error_codes*) = nullptr;
    decltype(&reb_simulation_integrate) integrate = nullptr;
    decltype(&reb_simulation_integrate_independent) independent = nullptr;
    decltype(&reb_integrator_ias15_reset) reset_ias15 = nullptr;
    decltype(&reb_orbit_from_particle_err) orbit = nullptr;
    decltype(&reb_simulation_diagnostics_begin) diagnostics_begin = nullptr;
    decltype(&reb_simulation_diagnostics_end) diagnostics_end = nullptr;
    decltype(&reb_simulation_trajectory_begin) trajectory_begin = nullptr;
    decltype(&reb_simulation_trajectory_end) trajectory_end = nullptr;
    void (*allocate_ias15)(reb_simulation*) = nullptr;
} api;
std::mutex api_mutex;
void* api_symbols[10] = {};
void* diagnostics_symbols[2] = {};
void* trajectory_symbols[3] = {};
class ManeuverSession;
struct FlightStage;
struct Context {
    uint64_t calls = 0;
    bool diagnostics = false;
    uint64_t metrics[16] = {};
    std::shared_ptr<Rail> rail;
    void (*after)(reb_simulation*) = nullptr;
    int error = 0;
    int32_t failed_particle = -1;
    std::vector<Burn> burns;
    std::shared_ptr<const Trajectory> trajectory;
    uint64_t trajectory_hash=1469598103934665603ULL;
    uint64_t trajectory_steps=0;
    decltype(reb_simulation::gravity) original_gravity = reb_simulation::REB_GRAVITY_BASIC;
    uint64_t force_metrics[6] = {};
    bool force_specialization = false;
    size_t force_lanes=1;
    std::vector<PreparedBurn> prepared_burns;
    RelativePair pair;
    std::shared_ptr<ManeuverSession> session;
    std::shared_ptr<FlightStage> stage;
    Context() { ++context_count; }
    ~Context() { --context_count; }
};
struct SealedTrajectory {
    RelativePair pair;
    std::shared_ptr<const Trajectory> trajectory;
    std::shared_ptr<const Rail> rail;
    std::vector<std::array<double,6>> endpoint;
    std::array<double,6> pair_delta{};
    double time=0;
    SealedTrajectory() { ++trajectory_handle_count; }
    ~SealedTrajectory() { --trajectory_handle_count; }
};
void cleanup(reb_simulation* sim) noexcept {
    delete static_cast<Context*>(sim->extras);
    sim->extras = nullptr;
    sim->extras_cleanup = nullptr;
    sim->additional_forces = nullptr;
}
Context* context(const reb_simulation* sim) noexcept {
    return sim && sim->extras_cleanup == cleanup ? static_cast<Context*>(sim->extras) : nullptr;
}
int direction(Context& ctx,reb_simulation* sim,const Segment& s,int32_t index,double meters,double elapsed,Vec& out,
              bool rail_ready=false) noexcept {
    if (index<0 || static_cast<unsigned>(index)>=sim->N || !ctx.pair.valid(sim->N)) return 8;
    const auto& pair=ctx.pair;
    const auto id=s.data.reference;
    if (s.data.frame && pair.active() && ((index==pair.follower && id==pair.anchor) ||
                                          (index==pair.anchor && id==pair.follower))) {
        // RTN/VNB of either member relative to the other. Never construct and
        // subtract two inertial states to recover this already local vector.
        const double origin[6]{};
        const double k=index==pair.follower ? meters : -meters;
        const auto& d=sim->particles[pair.follower];
        return s.direction_at(elapsed,{d.x*k,d.y*k,d.z*k},{d.vx*k,d.vy*k,d.vz*k},origin,out);
    }
    double p[6];
    ctx.pair.state(sim,index,p);
    if (s.data.mode==1 && s.has_origin && ctx.rail) {
        const InertialFrame original(s.epoch,s.origin.data());
        const auto shift=original.shift(ctx.rail->frame(),sim->t);
        for (size_t j=0;j<3;++j) {
            out[j]=shift[j].scale(meters).add(FrameScalar::sum(s.data.point[j],-p[j]*meters)).hi;
        }
        return normalize(out) ? 0 : 6;
    }
    double reference[6];
    const double* ref=nullptr;
    if (s.data.frame) {
        if (id>=0 && static_cast<unsigned>(id)<sim->N) {
            ctx.pair.state(sim,id,reference);
            for (double& value:reference) value*=meters;
            ref=reference;
        } else if (id<=-2 && ctx.rail && static_cast<size_t>(-int64_t(id)-2)<ctx.rail->bodies()) {
            if (!rail_ready && !ctx.rail->sample(sim->t)) return 5;
            const double* r=ctx.rail->states.data()+6*(-int64_t(id)-2);
            for (size_t j=0;j<6;++j) reference[j]=r[j]*meters;
            ref=reference;
        }
    }
    return s.direction_at(elapsed,{p[0]*meters,p[1]*meters,p[2]*meters},
                          {p[3]*meters,p[4]*meters,p[5]*meters},ref,out);
}
std::vector<PreparedBurn> prepare_burns(Context& ctx,const std::vector<Burn>& burns) {
    Timer timer(ctx.diagnostics ? &ctx.force_metrics[1] : nullptr);
    if (ctx.diagnostics) ++ctx.force_metrics[0];
    std::vector<PreparedBurn> prepared;
    prepared.reserve(burns.size());
    for (const auto& burn:burns) {
        const auto& s=*burn.segment;
        PreparedBurn value;
        // Equal keys preserve the interpolator's result for finite stage times.
        // Do not turn constant thrust into constant acceleration: fuel still varies.
        if (!s.thrust.empty() && std::all_of(s.thrust.begin(),s.thrust.end(),
                [&s](const auto& key) { return key.value==s.thrust.front().value; }))
            value.constant_thrust=s.thrust_at(0);
        value.fixed_direction=s.data.mode==0 && s.data.frame==0;
        if (value.fixed_direction)
            // Retain a failed normalization until a positive-thrust evaluation.
            value.direction_error=s.direction_at(0,{0,0,0},{0,0,0},nullptr,value.vector);
        prepared.push_back(value);
    }
    return prepared;
}
template<bool Specialized>
bool burn_forces(Context& ctx,reb_simulation* sim) noexcept {
    for (size_t i=0;i<ctx.burns.size();++i) {
        const auto& burn=ctx.burns[i];
        const auto& s=*burn.segment;
        const double elapsed=sim->t>=burn.cutoff ? s.data.duration : std::max(0.,sim->t-burn.ignition);
        const auto key=s.thrust_key(elapsed);
        double thrust;
        if constexpr (Specialized) {
            const auto& prepared=ctx.prepared_burns[i];
            thrust=prepared.constant_thrust>=0 && std::isfinite(elapsed) ?
                prepared.constant_thrust : s.thrust_at(elapsed,key);
        } else thrust=s.thrust_at(elapsed,key);
        if (thrust<=0) continue;
        double mass;
        if (sim->t>=burn.ignition && sim->t<burn.cutoff) {
            const double m=burn.mass_before-s.impulse(elapsed,key)/(s.data.isp*Plan::g0);
            mass=burn.plan->dry+burn.plan->balance(m);
        } else {
            // A stage may cross a boundary or be retried at an earlier epoch.
            const double t=std::min(sim->t,burn.cutoff);
            mass=burn.plan->dry+burn.plan->remaining(t,burn.start,t==burn.cutoff);
        }
        Vec vector;
        int error;
        if constexpr (Specialized) {
            const auto& prepared=ctx.prepared_burns[i];
            if (prepared.fixed_direction) {
                error=burn.particle<0 || static_cast<unsigned>(burn.particle)>=sim->N ?
                    8 : prepared.direction_error;
                vector=prepared.vector;
            } else error=direction(ctx,sim,s,burn.particle,burn.meters,elapsed,vector,true);
        } else error=direction(ctx,sim,s,burn.particle,burn.meters,elapsed,vector,true);
        if (!error) {
            Vec acceleration=times(vector,thrust/mass/burn.meters);
            for (double value:acceleration) if (!std::isfinite(value)) error=5;
            if (!error) {
                auto& p=sim->particles[burn.particle];
                p.ax+=acceleration[0]; p.ay+=acceleration[1]; p.az+=acceleration[2];
                if (burn.particle == ctx.pair.anchor) {
                    auto& d=sim->particles[ctx.pair.follower];
                    d.ax-=acceleration[0]; d.ay-=acceleration[1]; d.az-=acceleration[2];
                }
            }
        }
        if (error) { ctx.error=error; ctx.failed_particle=burn.particle; sim->status=REB_STATUS_USER; return false; }
    }
    return true;
}
void detailed_forces(reb_simulation* sim) noexcept {
    auto* ctx = context(sim);
    if (!ctx) return;
    ++ctx->calls;
    if (ctx->diagnostics) ++ctx->metrics[4];
    Timer force_timer(ctx->diagnostics ? &ctx->force_metrics[3] : nullptr);
    if (ctx->diagnostics) ++ctx->force_metrics[2];
    if (ctx->rail) {
        Timer rail_timer(ctx->diagnostics ? &ctx->force_metrics[4] : nullptr);
        auto& rail = *ctx->rail;
        if (!rail.sample(sim->t) || !ctx->pair.valid(sim->N) ||
            (ctx->pair.active() && !ctx->pair.gravity(sim,rail))) {
            ctx->error=5; sim->status=REB_STATUS_USER; return;
        }
        auto range=[&](unsigned first,unsigned stop) noexcept {
            const unsigned follower=unsigned(ctx->pair.follower);
            if (follower>=first && follower<stop)
                return rail_gravity(sim->particles,first,follower,rail) &&
                       rail_gravity(sim->particles,follower+1,stop,rail);
            return rail_gravity(sim->particles,first,stop,rail);
        };
        // The Rail cache is prepared once on the owner. Work items own
        // disjoint targets and accumulate the same ordered source list.
        bool ok=true;
        if (ctx->force_lanes>1 && !ctx->pair.active() && sim->N>=256) {
            const size_t lanes=ctx->force_lanes;
            std::array<int,4> passed{};
            try {
                shared_pool().run(lanes,lanes,[&](size_t i) noexcept {
                    passed[i]=range(sim->N*i/lanes,sim->N*(i+1)/lanes);
                });
                for (size_t i=0;i<lanes;++i) ok=ok && passed[i];
            } catch (...) { ctx->error=3; sim->status=REB_STATUS_USER; return; }
        } else ok=range(0,sim->N);
        if (!ok) { ctx->error=5; sim->status=REB_STATUS_USER; return; }
    }
    if (!ctx->burns.empty()) {
        Timer burn_timer(ctx->diagnostics ? &ctx->force_metrics[5] : nullptr);
        if (!(ctx->force_specialization ? burn_forces<true>(*ctx,sim) : burn_forces<false>(*ctx,sim))) return;
    }
    if (ctx->after) ctx->after(sim);
}
// Production callback without parallel dispatch or timing.
void forces(reb_simulation* sim) noexcept {
    auto* ctx = context(sim);
    if (!ctx) return;
    ++ctx->calls;
    if (ctx->diagnostics) ++ctx->metrics[4];
    if (ctx->rail) {
        auto& rail = *ctx->rail;
        if (!rail.sample(sim->t) || !rail_gravity(sim->particles,0,sim->N,rail)) {
            ctx->error=5; sim->status=REB_STATUS_USER; return;
        }
    }
    if (!ctx->burns.empty() && !burn_forces<false>(*ctx,sim)) return;
    if (ctx->after) ctx->after(sim);
}
bool owned_forces(const reb_simulation* sim) noexcept {
    return !sim->additional_forces || sim->additional_forces==forces || sim->additional_forces==detailed_forces;
}
bool needs_stage_velocities(const reb_simulation& sim,const Context& ctx) noexcept {
    if (!ctx.rail || ctx.after) return true;
    if (ctx.burns.empty()) return false;
    // Restrict the burn shortcut to ordinary, owned Rail IAS15 dynamics.
    // GLOBAL reads the last stage velocity to skip slowly varying particles.
    const auto mode=sim.ri_ias15.adaptive_mode;
    if (sim.integrator!=reb_simulation::REB_INTEGRATOR_IAS15 ||
        sim.gravity!=reb_simulation::REB_GRAVITY_NONE || sim.G!=0 ||
        sim.collision!=reb_simulation::REB_COLLISION_NONE || sim.N_var || sim.N_odes || sim.calculate_megno ||
        sim.heartbeat || sim.pre_timestep_modifications || sim.post_timestep_modifications ||
        (mode!=reb_integrator_ias15::REB_IAS15_PRS23 && mode!=reb_integrator_ias15::REB_IAS15_INDIVIDUAL &&
         mode!=reb_integrator_ias15::REB_IAS15_AARSETH85)) return true;
    // Rail and differential gravity read positions. Inertial curves and fuel
    // depend on time, fixed target points on position. Any RTN/VNB frame
    // requires current velocities for both the craft and its reference.
    return std::any_of(ctx.burns.begin(),ctx.burns.end(),
                       [](const Burn& b){ return b.segment->data.frame!=0; });
}
void select_forces(reb_simulation* sim,const Context& ctx) noexcept {
    // Re-evaluate at every bind, force transition and transaction restoration.
    sim->force_is_velocity_dependent=needs_stage_velocities(*sim,ctx);
    sim->additional_forces=ctx.force_lanes>1 || ctx.force_specialization || ctx.diagnostics || ctx.pair.active() ? detailed_forces : forces;
}
}

uint32_t the_orbit_game_fc_abi() { return 1; }
const char* the_orbit_game_fc_rebound_version() { return THE_ORBIT_GAME_REBOUND_VERSION; }
const char* the_orbit_game_fc_rebound_header() { return THE_ORBIT_GAME_REBOUND_HEADER_SHA256; }
size_t the_orbit_game_fc_layout(size_t* output, size_t capacity) {
    const size_t layout[] = {
        sizeof(reb_simulation), sizeof(reb_particle),
        offsetof(reb_simulation, t), offsetof(reb_simulation, G),
        offsetof(reb_simulation, N), offsetof(reb_simulation, particles),
        offsetof(reb_simulation, gravity), offsetof(reb_simulation, additional_forces),
        offsetof(reb_simulation, extras_cleanup), offsetof(reb_simulation, extras),
        offsetof(reb_simulation, force_is_velocity_dependent),
        offsetof(reb_particle, x), offsetof(reb_particle, vx),
        offsetof(reb_particle, ax), offsetof(reb_particle, m)
    };
    const size_t n = sizeof(layout)/sizeof(layout[0]);
    if (output && capacity >= n) std::copy(layout, layout+n, output);
    return n;
}
int the_orbit_game_fc_attach(reb_simulation* sim) {
    if (!sim) return 1;
    if (context(sim)) {
        if (!owned_forces(sim)) return 2;
        select_forces(sim,*context(sim));
        return 0;
    }
    // Refuse to overwrite REBOUNDx/other callback ownership.
    if (sim->extras || sim->extras_cleanup || sim->additional_forces) return 2;
    auto* ctx = new(std::nothrow) Context;
    if (!ctx) return 3;
    ctx->original_gravity = sim->gravity;
    sim->extras = ctx;
    sim->extras_cleanup = cleanup;
    sim->additional_forces = forces;
    return 0;
}
int the_orbit_game_fc_detach(reb_simulation* sim) {
    if (!context(sim)) return 2;
    sim->gravity = context(sim)->original_gravity;
    cleanup(sim);
    return 0;
}
int the_orbit_game_fc_states(const reb_simulation* sim, const int32_t* indices,
                   size_t count, double* output, size_t capacity) {
    if (!sim || (count && (!indices || !output)) || count > capacity/6) return 1;
    const auto* ctx=context(sim);
    const auto pair=ctx ? ctx->pair : RelativePair{};
    if (!pair.valid(sim->N)) return 2;
    for (size_t i=0; i<count; ++i)
        if (indices[i]<0 || static_cast<unsigned>(indices[i])>=sim->N) return 2;
    for (size_t i=0; i<count; ++i) {
        pair.state(sim,indices[i],output+6*i);
    }
    return 0;
}
uint64_t the_orbit_game_fc_contexts() { return context_count.load(); }
uint64_t the_orbit_game_fc_calls(const reb_simulation* sim) {
    const auto* ctx = context(sim);
    return ctx ? ctx->calls : 0;
}

int the_orbit_game_fc_diagnostics(reb_simulation* sim,int enabled) {
    auto* ctx=context(sim);
    if (!ctx || (enabled!=0 && enabled!=1) || (enabled && !api.diagnostics_begin)) return 1;
    if (!owned_forces(sim)) return 2;
    ctx->diagnostics=enabled;
    if (enabled) {
        std::fill(std::begin(ctx->metrics),std::end(ctx->metrics),0);
        std::fill(std::begin(ctx->force_metrics),std::end(ctx->force_metrics),0);
    }
    if (ctx->rail) {
        ctx->rail->diagnostics=enabled;
        if (enabled) ctx->rail->queries=ctx->rail->evaluations=0;
    }
    select_forces(sim,*ctx);
    return 0;
}
int the_orbit_game_fc_metrics(const reb_simulation* sim,uint64_t* output,size_t capacity) {
    const auto* ctx=context(sim);
    if (!ctx || !output || capacity<16) return 1;
    std::copy(std::begin(ctx->metrics),std::end(ctx->metrics),output);
    if (ctx->rail) {
        output[5]=ctx->rail->queries;
        output[6]=ctx->rail->evaluations;
    }
    return 0;
}
int the_orbit_game_fc_force_lanes(reb_simulation* sim,size_t lanes) {
    auto* ctx=context(sim);
    if (!ctx || !ctx->rail || ctx->after || !owned_forces(sim) || !lanes || lanes>4 ||
        (lanes>1 && ctx->pair.active())) return 1;
    ctx->force_lanes=lanes;
    select_forces(sim,*ctx);
    return 0;
}
int the_orbit_game_fc_force_specialization(reb_simulation* sim,int enabled) {
    auto* ctx=context(sim);
    if (!ctx || (enabled!=0 && enabled!=1)) return 1;
    if (!owned_forces(sim)) return 2;
    try {
        if (enabled && !ctx->force_specialization) {
            auto prepared=prepare_burns(*ctx,ctx->burns);
            ctx->prepared_burns.swap(prepared);
        }
        ctx->force_specialization=enabled;
        select_forces(sim,*ctx);
        return 0;
    } catch (...) { return 3; }
}
int the_orbit_game_fc_force_metrics(const reb_simulation* sim,uint64_t* output,size_t capacity) {
    const auto* ctx=context(sim);
    if (!ctx || !output || capacity<6) return 1;
    std::copy(std::begin(ctx->force_metrics),std::end(ctx->force_metrics),output);
    return 0;
}

int the_orbit_game_fc_rail(reb_simulation* sim, int fd, size_t offset, size_t frames,
                 size_t bodies, double dt, double g, double softening,
                 const int32_t* indices, const double* masses, size_t count) {
    auto* ctx = context(sim);
    if (!ctx || sim->G!=0) return 2;
    for (unsigned i=0; i<sim->N; ++i) if (sim->particles[i].m!=0) return 2;
    try {
        auto rail = std::make_unique<Rail>(fd, offset, frames, bodies, dt, g, softening, indices, masses, count);
        rail->diagnostics=ctx->diagnostics;
        ctx->rail = std::move(rail);
        return the_orbit_game_fc_bind(sim, ctx->after);
    } catch (const std::bad_alloc&) { return 3; }
      catch (...) { return 4; }
}
int the_orbit_game_fc_rail_sample(reb_simulation* sim, double t, double* output, size_t capacity) {
    auto* ctx = context(sim);
    if (!ctx || !ctx->rail || !output || capacity<ctx->rail->states.size()) return 1;
    if (!ctx->rail->sample(t)) return 5;
    std::copy(ctx->rail->states.begin(), ctx->rail->states.end(), output);
    return 0;
}
int the_orbit_game_fc_rail_v2(reb_simulation* sim, int fd, size_t offset, size_t frames,
    size_t bodies, double dt, double g, double softening,
    const int32_t* indices, const double* masses, size_t count, double start, double end) {
    return the_orbit_game_fc_rail_inertial_v2(sim,fd,offset,frames,bodies,dt,g,softening,
                                   indices,masses,count,start,end,-1);
}
static int configure_hermite(reb_simulation* sim, int fd, size_t offset, size_t frames,
    size_t bodies, double dt, double g, double softening,
    const int32_t* indices, const double* masses, size_t count, double start, double end, int32_t origin,
    const InertialFrame* frame) {
    auto* ctx=context(sim);
    if (!ctx || sim->G!=0 || !owned_forces(sim) || !ctx->pair.valid(sim->N) ||
        (ctx->pair.active() && ctx->after)) return 2;
    for (unsigned i=0;i<sim->N;++i) if(sim->particles[i].m!=0) return 2;
    try {
        auto rail=std::make_shared<Rail>(fd,offset,frames,bodies,dt,g,softening,indices,masses,count,true,start,end,origin,frame);
        rail->diagnostics=ctx->diagnostics;
        ctx->rail=std::move(rail);
        ctx->trajectory.reset();
        return the_orbit_game_fc_bind(sim,ctx->after);
    } catch(const std::bad_alloc&) { return 3; } catch(...) { return 4; }
}
int the_orbit_game_fc_rail_inertial_v2(reb_simulation* sim, int fd, size_t offset, size_t frames,
    size_t bodies, double dt, double g, double softening,
    const int32_t* indices, const double* masses, size_t count, double start, double end, int32_t origin) {
    return configure_hermite(sim,fd,offset,frames,bodies,dt,g,softening,indices,masses,count,start,end,origin,nullptr);
}
int the_orbit_game_fc_rail_frame_v2(reb_simulation* sim, int fd, size_t offset, size_t frames,
    size_t bodies, double dt, double g, double softening,
    const int32_t* indices, const double* masses, size_t count, double start, double end,
    double epoch, const double* origin) {
    try {
        const InertialFrame frame(epoch,origin);
        return configure_hermite(sim,fd,offset,frames,bodies,dt,g,softening,indices,masses,count,start,end,-1,&frame);
    } catch(...) { return 4; }
}
int the_orbit_game_fc_rebase(reb_simulation* sim,double epoch,const double* origin) {
    auto* ctx=context(sim);
    if (!ctx || !ctx->rail || ctx->after || !owned_forces(sim) || !ctx->pair.valid(sim->N) ||
        sim->G!=0 || sim->integrator!=reb_simulation::REB_INTEGRATOR_IAS15 || sim->N_var ||
        sim->status!=REB_STATUS_SUCCESS || !std::isfinite(sim->t)) return 2;
    auto& ri=sim->ri_ias15;
    const bool cold=!ri.N_allocated;
    if ((cold && sim->N && !api.allocate_ias15) ||
        (!cold && (ri.N_allocated!=3ULL*sim->N || !ri.csx || !ri.csv || !ri.x0 || !ri.v0)) ||
        (ri.N_allocated_map && (!ri.map || ri.N_allocated_map<sim->N))) return 2;
    try {
        const InertialFrame frame(epoch,origin);
        auto rail=std::make_shared<Rail>(*ctx->rail,frame);
        if (!rail->sample(sim->t)) return 5;
        rail->diagnostics=ctx->diagnostics;
        rail->queries=ctx->rail->queries;
        rail->evaluations=ctx->rail->evaluations;
        const auto shift=ctx->rail->frame().shift(frame,sim->t);
        std::vector<std::array<FrameScalar,6>> staged(sim->N);
        for (size_t i=0;i<sim->N;++i) {
            if (sim->particles[i].m!=0 || (ri.N_allocated_map && size_t(ri.map[i])!=i)) return 2;
            double row[6];
            RelativePair{}.state(sim,i,row); // raw particles, never reconstructed followers
            for (size_t j=0;j<6;++j) {
                // IAS15 stores the opposite sign to the low part of a sum.
                const double c=cold ? 0. : (j<3 ? ri.csx : ri.csv)[3*i+j%3];
                FrameScalar value{row[j],-c};
                if (i!=size_t(ctx->pair.follower)) value=value.add(shift[j]);
                if (!std::isfinite(value.hi) || !std::isfinite(value.lo)) return 9;
                staged[i][j]=value;
            }
        }
        // All validation and staging finished. A newly reset simulation needs
        // storage for low parts even when the first step is still in the future.
        if (cold && sim->N) {
            api.allocate_ias15(sim);
            std::fill_n(ri.at,ri.N_allocated,0.);
            std::fill_n(ri.a0,ri.N_allocated,0.);
            std::fill_n(ri.csa0,ri.N_allocated,0.);
        }
        for (size_t i=0;i<sim->N;++i) {
            if (i==size_t(ctx->pair.follower) && !cold) continue;
            const auto& r=staged[i];
            auto& p=sim->particles[i];
            p.x=r[0].hi; p.y=r[1].hi; p.z=r[2].hi;
            p.vx=r[3].hi; p.vy=r[4].hi; p.vz=r[5].hi;
            for (size_t j=0;j<3;++j) {
                ri.x0[3*i+j]=r[j].hi; ri.v0[3*i+j]=r[j+3].hi;
                ri.csx[3*i+j]=-r[j].lo; ri.csv[3*i+j]=-r[j+3].lo;
            }
        }
        // With unrotated axes and constant boosts the acceleration series and
        // accepted step sizes remain valid. Preserve all b/e/br/er histories.
        ctx->rail=std::move(rail);
        ctx->trajectory.reset();
        sim->gravity=reb_simulation::REB_GRAVITY_NONE;
        select_forces(sim,*ctx);
        return 0;
    } catch(const std::bad_alloc&) { return 3; } catch(...) { return 4; }
}
int the_orbit_game_fc_rail_selected(const reb_simulation* sim, double t, size_t body, double* output, size_t capacity) {
    const auto* ctx=context(sim);
    if(!ctx || !ctx->rail || !output || capacity<6) return 1;
    double row[6];
    if(!ctx->rail->selected(t,body,row)) return 5;
    std::copy(row,row+6,output);
    return 0;
}
int the_orbit_game_fc_relative_pair(reb_simulation* sim,int32_t follower,int32_t anchor) {
    auto* ctx=context(sim);
    const RelativePair layout{follower,anchor};
    if (!ctx || !ctx->rail || !owned_forces(sim) || ctx->after || !layout.valid(sim->N) ||
        (!layout.active() && (follower!=-1 || anchor!=-1))) return 2;
    ctx->pair=layout;
    ctx->trajectory.reset();
    select_forces(sim,*ctx);
    return 0;
}
int the_orbit_game_fc_bind(reb_simulation* sim, void (*after)(reb_simulation*)) {
    auto* ctx = context(sim);
    if (!ctx) return 2;
    if (!owned_forces(sim) || !ctx->pair.valid(sim->N) || (ctx->pair.active() && after)) return 2;
    if (ctx->rail) {
        if (sim->G!=0) return 2;
        for (unsigned i=0; i<sim->N; ++i) if (sim->particles[i].m!=0) return 2;
        sim->gravity=reb_simulation::REB_GRAVITY_NONE;
    }
    ctx->after=after;
    select_forces(sim,*ctx);
    return 0;
}
int the_orbit_game_fc_error(reb_simulation* sim, int clear) {
    auto* ctx = context(sim);
    if (!ctx) return 2;
    int result = ctx->error;
    if (clear) ctx->error=0;
    return result;
}

int the_orbit_game_fc_rebound_api(void* const* symbols,size_t count) {
    if (!symbols || (count!=5 && count!=10)) return 1;
    try {
    std::lock_guard<std::mutex> lock(api_mutex);
    for (size_t i=0;i<count;++i)
        if (!symbols[i] || (api_symbols[i] && api_symbols[i]!=symbols[i])) return 2;
    if (api_symbols[0]) return 0;
    std::copy(symbols,symbols+count,api_symbols);
    api.create=reinterpret_cast<decltype(api.create)>(symbols[0]);
    api.copy=reinterpret_cast<decltype(api.copy)>(symbols[1]);
    api.free=reinterpret_cast<decltype(api.free)>(symbols[2]);
    api.integrate=reinterpret_cast<decltype(api.integrate)>(symbols[3]);
    api.orbit=reinterpret_cast<decltype(api.orbit)>(symbols[4]);
    if (count==10) {
        api.save=reinterpret_cast<decltype(api.save)>(symbols[5]);
        api.release=reinterpret_cast<decltype(api.release)>(symbols[6]);
        api.clear=reinterpret_cast<decltype(api.clear)>(symbols[7]);
        api.init=reinterpret_cast<decltype(api.init)>(symbols[8]);
        api.read=reinterpret_cast<decltype(api.read)>(symbols[9]);
    }
    return 0;
    } catch (...) { return 3; }
}
int the_orbit_game_fc_diagnostics_api(void* const* symbols,size_t count) {
    if (!symbols || count!=2) return 1;
    try {
        std::lock_guard<std::mutex> lock(api_mutex);
        for (size_t i=0;i<count;++i)
            if (!symbols[i] || (diagnostics_symbols[i] && diagnostics_symbols[i]!=symbols[i])) return 2;
        if (diagnostics_symbols[0]) return 0;
        std::copy(symbols,symbols+count,diagnostics_symbols);
        api.diagnostics_begin=reinterpret_cast<decltype(api.diagnostics_begin)>(symbols[0]);
        api.diagnostics_end=reinterpret_cast<decltype(api.diagnostics_end)>(symbols[1]);
        return 0;
    } catch (...) { return 3; }
}
int the_orbit_game_fc_plan_create(const FCSegment* segments,size_t n,const FCThrustKey* thrust,size_t nt,
                        const FCDirectionKey* direction_keys,size_t nd,double fuel,double dry,void** output) {
    if (!output) return 1;
    *output=nullptr;
    try {
        auto plan=std::make_shared<const Plan>(segments,n,thrust,nt,direction_keys,nd,fuel,dry);
        *output=new PlanHandle(std::move(plan));
        return 0;
    } catch (const std::bad_alloc&) { return 3; }
      catch (...) { return 4; }
}
void the_orbit_game_fc_plan_free(void* plan) { delete static_cast<PlanHandle*>(plan); }
int the_orbit_game_fc_plan_frame(void* handle,double epoch,const double* state) {
    if (!handle || !state || !std::isfinite(epoch)) return 1;
    try {
        const InertialFrame frame(epoch,state);
        auto& plan=*static_cast<PlanHandle*>(handle);
        auto copy=std::make_shared<Plan>(*plan);
        for (auto& segment:copy->segments) if (segment.data.mode==1) {
            segment.has_origin=true;
            segment.epoch=epoch;
            segment.origin=frame.state;
        }
        plan=std::move(copy);
        return 0;
    } catch (...) { return 4; }
}
double the_orbit_game_fc_plan_fuel(void* plan,double elapsed) {
    return the_orbit_game_fc_plan_fuel_at(plan,elapsed,0.,0);
}
double the_orbit_game_fc_plan_fuel_at(void* plan,double now,double epoch,int left) {
    return plan ? (*static_cast<PlanHandle*>(plan))->remaining(now,epoch,left!=0) : std::numeric_limits<double>::quiet_NaN();
}
double the_orbit_game_fc_plan_next(void* plan,double now,double start,double target) {
    return plan ? (*static_cast<PlanHandle*>(plan))->next(now,start,target) : target;
}
int the_orbit_game_fc_plan_active(void* plan,double elapsed) {
    return the_orbit_game_fc_plan_active_at(plan,elapsed,0.);
}
int the_orbit_game_fc_plan_active_at(void* plan,double now,double epoch) {
    if (!plan) return -1;
    const auto& p=**static_cast<PlanHandle*>(plan);
    int i=p.index(now,epoch);
    return i>=0 && p.segments[i].data.kind && now<p.segments[i].end_at(epoch) ? i : -1;
}
int the_orbit_game_fc_plan_due(void* plan,double now,double start,int32_t* output,size_t capacity) {
    if (!plan) return -1;
    const auto& p=**static_cast<PlanHandle*>(plan);
    if (!output || capacity<p.segments.size()) return -1;
    int n=0;
    for (size_t i=0;i<p.segments.size();++i) {
        const auto& s=p.segments[i].data;
        double t=start+s.start;
        if (t==now || (!s.kind && t<=now)) output[n++]=static_cast<int32_t>(i);
    }
    return n;
}
int the_orbit_game_fc_burns(reb_simulation* sim,const FCBurnInput* inputs,size_t count) {
    auto* ctx=context(sim);
    if (!ctx || (count && !inputs)) return 1;
    try {
        std::vector<Burn> burns;
        burns.reserve(count);
        for (size_t i=0;i<count;++i) {
            const auto& b=inputs[i];
            if (!b.plan || b.particle<0 || static_cast<unsigned>(b.particle)>=sim->N ||
                !std::isfinite(b.start) || !std::isfinite(b.meters) || b.meters<=0) return 4;
            auto plan=*static_cast<PlanHandle*>(b.plan);
            if (b.segment<0 || static_cast<size_t>(b.segment)>=plan->segments.size() ||
                !plan->segments[b.segment].data.kind) return 4;
            burns.push_back({std::move(plan),b.particle,b.segment,b.start,b.meters});
        }
        std::vector<PreparedBurn> prepared;
        if (ctx->force_specialization) prepared=prepare_burns(*ctx,burns);
        ctx->burns.swap(burns);
        ctx->prepared_burns.swap(prepared);
        sim->force_is_velocity_dependent=needs_stage_velocities(*sim,*ctx);
        return 0;
    } catch (...) { return 3; }
}
int the_orbit_game_fc_sample_thrust(const reb_simulation* sim,const FCBurnInput* inputs,size_t count,
        const double* rows,size_t row_count,double t,double factor,double* out,size_t capacity) {
    const auto* ctx=context(sim);
    if (!ctx || row_count!=sim->N || count>row_count || count>capacity/3 ||
        (count && (!inputs || !rows || !out)) || !std::isfinite(t) || !std::isfinite(factor)) return 1;
    int32_t cached=-1;
    double external[6];
    for (size_t i=0;i<count;++i) {
        const auto& b=inputs[i];
        if (!b.plan || size_t(b.particle)>=row_count || !std::isfinite(b.meters) ||
            b.meters<=0 || !std::isfinite(b.start)) return 1;
        const auto& plan=**static_cast<const PlanHandle*>(b.plan);
        if (size_t(b.segment)>=plan.segments.size()) return 1;
        const auto& s=plan.segments[b.segment];
        if (!s.data.kind || (s.data.mode==1 && s.has_origin)) return 1;
        const double* p=rows+6*b.particle;
        double reference[6];
        if (s.data.frame) {
            const int32_t id=s.data.reference;
            const double* source;
            if (id>=0 && size_t(id)<row_count) source=rows+6*size_t(id);
            else if (id<=-2 && ctx->rail) {
                if (id!=cached && !ctx->rail->selected(t,size_t(-int64_t(id)-2),external)) return 5;
                source=external;
                cached=id;
            } else return 8;
            for (int k=0;k<6;++k) reference[k]=source[k]*b.meters;
        }
        const double elapsed=s.elapsed_at(t,b.start);
        Vec d;
        if (int code=s.direction_at(elapsed,{p[0]*b.meters,p[1]*b.meters,p[2]*b.meters},
            {p[3]*b.meters,p[4]*b.meters,p[5]*b.meters},s.data.frame ? reference : nullptr,d)) return code;
        const double mass=plan.dry+plan.remaining(t,b.start);
        const double scale=s.thrust_at(elapsed)*factor/mass;
        for (int k=0;k<3;++k) {
            const double value=d[k]*scale;
            if (!std::isfinite(value)) return 5;
            out[3*i+k]=value;
        }
    }
    return 0;
}
int the_orbit_game_fc_kick(reb_simulation* sim,void* handle,int32_t segment,int32_t particle,double meters) {
    auto* ctx=context(sim);
    if (!ctx || !handle || !std::isfinite(meters) || meters<=0) return 1;
    const auto& plan=**static_cast<PlanHandle*>(handle);
    if (segment<0 || static_cast<size_t>(segment)>=plan.segments.size()) return 4;
    const auto& s=plan.segments[segment];
    if (s.data.kind) return 4;
    Vec vector;
    int error=direction(*ctx,sim,s,particle,meters,0,vector);
    if (error) return error;
    Vec delta=times(vector,s.data.dv/meters);
    auto& p=sim->particles[particle];
    if (!std::isfinite(p.vx+delta[0]) || !std::isfinite(p.vy+delta[1]) || !std::isfinite(p.vz+delta[2])) return 5;
    if (particle==ctx->pair.anchor) {
        auto& d=sim->particles[ctx->pair.follower];
        if (!std::isfinite(d.vx-delta[0]) || !std::isfinite(d.vy-delta[1]) || !std::isfinite(d.vz-delta[2])) return 5;
        d.vx-=delta[0]; d.vy-=delta[1]; d.vz-=delta[2];
    }
    p.vx+=delta[0]; p.vy+=delta[1]; p.vz+=delta[2];
    return 0;
}
namespace {
uint64_t cpu_ns() noexcept {
    timespec t{};
    clock_gettime(CLOCK_THREAD_CPUTIME_ID,&t);
    return uint64_t(t.tv_sec)*1000000000+uint64_t(t.tv_nsec);
}
struct Observer {
    reb_simulation* sim;
    int error;
    Observer(reb_simulation* s,Context* ctx):sim(ctx->diagnostics ? s : nullptr),
        error(sim ? api.diagnostics_begin(sim,ctx->metrics) : 0) {}
    ~Observer() { if (sim && !error) api.diagnostics_end(sim); }
};
// One complete integrator checkpoint per bounded transaction. Context-owned
// plans and Rail mappings are immutable during a transaction; diagnostics count
// attempted work and deliberately survive rollback.
struct Transaction {
    reb_simulation* sim;
    Context* ctx;
    std::unique_ptr<char,decltype(api.release)> checkpoint{nullptr,api.release};
    std::unique_ptr<reb_simulation,decltype(api.free)> legacy{nullptr,api.free};
    size_t bytes=0;
    Transaction(reb_simulation* s,Context* c):sim(s),ctx(c) {}
    int save() {
        Timer timer(ctx->diagnostics ? &ctx->metrics[12] : nullptr);
        if (!api.save) {
            legacy.reset(api.create());
            if (!legacy) return 3;
            auto warnings=REB_SIMULATION_BINARY_WARNING_NONE;
            api.copy(legacy.get(),sim,&warnings);
            return (int(warnings)&~int(REB_SIMULATION_BINARY_WARNING_POINTERS)) ? 10 : 0;
        }
        char* data=nullptr;
        api.save(sim,&data,&bytes);
        checkpoint.reset(data);
        if (!checkpoint || !bytes) return 3;
        if (ctx->diagnostics) { ++ctx->metrics[2]; ctx->metrics[3]+=bytes; }
        return 0;
    }
    int rollback(int error) {
        if (ctx->diagnostics) ++ctx->metrics[11];
        FILE* stream=checkpoint ? fmemopen(checkpoint.get(),bytes,"rb") : nullptr;
        if (checkpoint && !stream) return 10;
        sim->extras=nullptr; sim->extras_cleanup=nullptr;
        auto warnings=REB_SIMULATION_BINARY_WARNING_NONE;
        if (stream) {
            api.clear(sim);
            api.init(sim);
            api.read(sim,stream,&warnings);
            fclose(stream);
        } else {
            api.copy(sim,legacy.get(),&warnings);
        }
        sim->extras=ctx; sim->extras_cleanup=cleanup;
        select_forces(sim,*ctx);
        if (ctx->rail) ctx->rail->invalidate();
        // A corrupt restoration is never treated as a recoverable craft error.
        if (int(warnings)&~int(REB_SIMULATION_BINARY_WARNING_POINTERS)) error=10;
        ctx->error=error;
        return error;
    }
};
struct FlightStage {
    Transaction entry;
    std::shared_ptr<const Trajectory> trajectory;
    uint64_t hash, steps;
    bool used=false;
    FlightStage(reb_simulation* sim,Context* ctx):entry(sim,ctx),trajectory(ctx->trajectory),
        hash(ctx->trajectory_hash),steps(ctx->trajectory_steps) {}
};
int advance_unchecked(reb_simulation* sim,Context* ctx,double target,bool independent=false) {
    ctx->error=0;
    ctx->failed_particle=-1;
    if (!sim->N) { sim->t=target; return 0; }
    if (target==sim->t) return 0;
    if (ctx->diagnostics) ++ctx->metrics[7];
    sim->exact_finish_time=1;
    int status;
    {
        Timer timer(ctx->diagnostics ? &ctx->metrics[13] : nullptr);
        uint64_t cpu=ctx->diagnostics ? cpu_ns() : 0;
        status=(independent ? api.independent : api.integrate)(sim,target);
        if (ctx->diagnostics) ctx->metrics[14]+=cpu_ns()-cpu;
    }
    int error=ctx->error;
    if (!error && status) error=20+status;
    for (unsigned i=0;!error && i<sim->N;++i) {
        const auto& p=sim->particles[i];
        if (!std::isfinite(p.x) || !std::isfinite(p.y) || !std::isfinite(p.z) ||
            !std::isfinite(p.vx) || !std::isfinite(p.vy) || !std::isfinite(p.vz)) error=9;
    }
    ctx->error=error;
    return error;
}
}
int the_orbit_game_fc_stage(reb_simulation* sim) {
    auto* ctx=context(sim);
    if (!ctx || !ctx->session || !api.save || ctx->after || ctx->stage) return 1;
    try {
        auto stage=std::make_shared<FlightStage>(sim,ctx);
        if (int code=stage->entry.save()) return code;
        ctx->stage=std::move(stage);
        return 0;
    } catch (...) { return 3; }
}
int the_orbit_game_fc_finish_stage(reb_simulation* sim,int accept) {
    auto* ctx=context(sim);
    if (!ctx || !ctx->stage || (accept!=0 && accept!=1)) return 1;
    auto stage=std::move(ctx->stage);
    if (accept) return 0;
    ctx->trajectory=std::move(stage->trajectory);
    ctx->trajectory_hash=stage->hash;
    ctx->trajectory_steps=stage->steps;
    ctx->session.reset();
    ctx->burns.clear();
    ctx->prepared_burns.clear();
    return stage->entry.rollback(0);
}
int the_orbit_game_fc_advance(reb_simulation* sim,double target) {
    auto* ctx=context(sim);
    if (!ctx || !api.create || !std::isfinite(target) || target<sim->t) return 1;
    if (int code=the_orbit_game_fc_bind(sim,nullptr)) return code;
    Observer observer(sim,ctx);
    if (observer.error) return 11;
    Transaction transaction(sim,ctx);
    if (sim->N && target!=sim->t && (ctx->rail || !ctx->burns.empty()))
        if (int code=transaction.save()) return code;
    int error=advance_unchecked(sim,ctx,target);
    return error && (transaction.checkpoint || transaction.legacy) ? transaction.rollback(error) : error;
}
int32_t the_orbit_game_fc_error_particle(const reb_simulation* sim) {
    const auto* ctx=context(sim);
    return ctx ? ctx->failed_particle : -1;
}

int the_orbit_game_fc_trajectory_api(void* const* symbols,size_t count) {
    if (!symbols || (count!=2 && count!=3) || !symbols[0] || !symbols[1] || (count==3 && !symbols[2])) return 1;
    try {
    std::lock_guard<std::mutex> guard(api_mutex);
    for (size_t i=0;i<count;++i) if (trajectory_symbols[i] && trajectory_symbols[i]!=symbols[i]) return 2;
    std::copy(symbols,symbols+count,trajectory_symbols);
    api.trajectory_begin=reinterpret_cast<decltype(api.trajectory_begin)>(symbols[0]);
    api.trajectory_end=reinterpret_cast<decltype(api.trajectory_end)>(symbols[1]);
    if (count==3) api.allocate_ias15=reinterpret_cast<decltype(api.allocate_ias15)>(symbols[2]);
    return 0;
    } catch (...) { return 3; }
}
int the_orbit_game_fc_trajectory_advance(reb_simulation* sim,double target) {
    auto* ctx=context(sim);
    if (!ctx || !api.trajectory_begin || !api.create || !std::isfinite(target) || target<sim->t ||
        sim->integrator!=reb_simulation::REB_INTEGRATOR_IAS15) return 1;
    if (target==sim->t) return 0;
    if (int code=the_orbit_game_fc_bind(sim,nullptr)) return code;
    Observer observer(sim,ctx);
    if (observer.error) return 11;
    try {
        auto staged=std::make_shared<Trajectory>();
        const double initial_time=sim->t;
        Transaction local(sim,ctx);
        // Only the first attempt starts exactly at the outer checkpoint.
        // A retry after a per-craft failure has a different force set.
        const bool reuse=ctx->stage && !ctx->stage->used;
        Transaction& transaction=reuse ? ctx->stage->entry : local;
        if (reuse) ctx->stage->used=true;
        else if (int code=transaction.save()) return code;
        if (api.trajectory_begin(sim,Trajectory::observe,staged.get())) return 11;
        int error=advance_unchecked(sim,ctx,target);
        api.trajectory_end(sim);
        if (staged->error) error=staged->error;
        else if (staged->stopped && error==20+REB_STATUS_USER) {
            error=0; sim->status=REB_STATUS_SUCCESS; sim->dt=staged->resume_dt;
        }
        if (error) return transaction.rollback(error);
        if (!sim->N) try {
            TrajectoryStep empty; empty.begin=initial_time; empty.end=sim->t; empty.dt=sim->t-initial_time;
            staged->steps.push_back(std::move(empty)); staged->bytes=3*sizeof(TrajectoryStep);
        } catch (...) { return transaction.rollback(3); }
        ctx->error=0;
        for (const auto& step:staged->steps) {
            for (double value:{step.begin,step.end}) {
                uint64_t bits; std::memcpy(&bits,&value,sizeof(bits));
                ctx->trajectory_hash=(ctx->trajectory_hash^bits)*1099511628211ULL;
            }
        }
        ctx->trajectory_steps+=staged->steps.size();
        ctx->trajectory=std::move(staged);
        return 0;
    } catch (const std::bad_alloc&) { return 3; }
}
int the_orbit_game_fc_trajectory_info(const reb_simulation* sim,uint64_t* out,size_t capacity) {
    const auto* ctx=context(sim);
    if (!ctx || !out || capacity<4) return 1;
    out[0]=ctx->trajectory_steps; out[1]=ctx->trajectory_hash;
    out[2]=ctx->trajectory ? ctx->trajectory->bytes : 0;
    out[3]=ctx->trajectory ? ctx->trajectory->steps.size() : 0;
    return 0;
}
int the_orbit_game_fc_trajectory_intervals(const reb_simulation* sim,double* out,size_t capacity) {
    const auto* ctx=context(sim);
    if (!ctx || !ctx->trajectory || ctx->trajectory->steps.size()>capacity/2 || !out) return 1;
    size_t i=0;
    for (const auto& step:ctx->trajectory->steps) { out[i++]=step.begin; out[i++]=step.end; }
    return 0;
}
int the_orbit_game_fc_trajectory_kinds(const reb_simulation* sim,const double* times,size_t count,uint8_t* out,size_t capacity) {
    const auto* ctx=context(sim);
    if (!ctx || count>capacity || count>262144 || (count && (!out || !times))) return 1;
    try {
        std::vector<uint8_t> kinds(count);
        for (size_t i=0;i<count;++i) {
            const auto* step=ctx->trajectory ? ctx->trajectory->at(times[i]) : nullptr;
            if (!std::isfinite(times[i]) || (times[i]!=sim->t && !step)) return 13;
            kinds[i]=times[i]==sim->t || (step && (times[i]==step->begin || times[i]==step->end)) ? 0 : 1;
        }
        std::copy(kinds.begin(),kinds.end(),out);
        return 0;
    } catch (...) { return 3; }
}

int the_orbit_game_fc_trajectory_retain(const reb_simulation* sim,void** handle,size_t* bytes) {
    const auto* ctx=context(sim);
    if (!ctx || !ctx->trajectory || !handle || !bytes || !ctx->pair.valid(sim->N)) return 1;
    try {
        auto value=std::make_unique<SealedTrajectory>();
        value->trajectory=ctx->trajectory; value->rail=ctx->rail; value->time=sim->t;
        value->pair=ctx->pair;
        value->endpoint.resize(sim->N);
        for (size_t i=0;i<sim->N;++i) {
            value->pair.state(sim,i,value->endpoint[i].data());
        }
        if (ctx->pair.active())
            RelativePair{}.state(sim,ctx->pair.follower,value->pair_delta.data());
        // Charge shared window/rail scratch conservatively on every handle.
        *bytes=sizeof(SealedTrajectory)+ctx->trajectory->bytes+value->endpoint.capacity()*48+4096+
            (ctx->rail ? ctx->rail->bodies()*256 : 0);
        *handle=value.release(); return 0;
    } catch (...) { return 3; }
}
void the_orbit_game_fc_trajectory_free(void* handle) { delete static_cast<SealedTrajectory*>(handle); }
uint64_t the_orbit_game_fc_trajectory_handles(void) { return trajectory_handle_count; }
namespace {
struct WindowView {
    const reb_simulation* sim;
    const SealedTrajectory* sealed;
    const Trajectory* trajectory;
    const Rail* rail;
    RelativePair pair;
    double now;

    explicit WindowView(const SealedTrajectory& s)
        :sim(nullptr),sealed(&s),trajectory(s.trajectory.get()),rail(s.rail.get()),pair(s.pair),now(s.time) {}
    WindowView(const reb_simulation& s,const Context& c)
        :sim(&s),sealed(nullptr),trajectory(c.trajectory.get()),rail(c.rail.get()),pair(c.pair),now(s.t) {}

    bool valid(const int32_t* ids,size_t bodies) const noexcept {
        const size_t count=sim ? sim->N : sealed->endpoint.size();
        if ((bodies && !ids) || !pair.valid(count)) return false;
        for (size_t j=0;j<bodies;++j) {
            const int64_t id=ids[j];
            if (id==THE_ORBIT_GAME_FC_PAIR_DELTA) {
                if (!pair.active()) return false;
            } else if (id>=0 ? size_t(id)>=count : (id==-1 || !rail || size_t(-id-2)>=rail->bodies()))
                return false;
        }
        return true;
    }

    // The selected interval is shared by all columns and their kind flag.
    int read(const double* times,size_t samples,const int32_t* ids,size_t bodies,
             double meters,double* out,uint8_t* kinds,bool pair_frame=false) const noexcept {
        const RelativePair layout=pair_frame ? RelativePair{} : pair;
        size_t cursor=0;
        for (size_t i=0;i<samples;++i) {
            const double t=times[i];
            if (!std::isfinite(t)) return 13;
            const bool endpoint=t==now;
            const auto* step=endpoint || !trajectory ? nullptr : trajectory->locate(t,cursor);
            if (!endpoint && !step) return 13;
            if (kinds) kinds[i]=endpoint || t==step->begin || t==step->end ? 0 : 1;
            double anchor[6];
            if (pair_frame) {
                if (endpoint) layout.state(sim,pair.anchor,anchor);
                else if (!layout.sample(*step,pair.anchor,t,anchor)) return 13;
            }
            for (size_t j=0;j<bodies;++j) {
                double* row=out+(i*bodies+j)*6;
                const int32_t id=ids[j];
                if (id==THE_ORBIT_GAME_FC_PAIR_DELTA) {
                    if (!endpoint) {
                        if (!RelativePair{}.sample(*step,pair.follower,t,row)) return 13;
                    } else if (sealed) std::copy_n(sealed->pair_delta.data(),6,row);
                    else RelativePair{}.state(sim,pair.follower,row);
                } else if (id<0) {
                    if (!rail->selected(t,size_t(-int64_t(id)-2),row)) return 5;
                } else if (endpoint) {
                    // The current state includes impulses applied after sealing.
                    if (sealed) std::copy_n(sealed->endpoint[id].data(),6,row);
                    else layout.state(sim,id,row);
                } else if (!layout.sample(*step,id,t,row)) return 13;
                if (pair_frame && id!=pair.follower && id!=THE_ORBIT_GAME_FC_PAIR_DELTA)
                    for (int k=0;k<6;++k) row[k]-=anchor[k];
                for (int k=0;k<6;++k) { row[k]*=meters; if (!std::isfinite(row[k])) return 9; }
            }
        }
        return 0;
    }
};

bool window_buffers(const double* times,size_t samples,size_t bodies,double meters,
                    double* out,size_t capacity) noexcept {
    return std::isfinite(meters) && meters>0 && (!samples || times) && bodies<=262144 &&
           samples<=262144/std::max(size_t(1),bodies) && bodies<=capacity/6 &&
           (!bodies || (samples<=capacity/(6*bodies) && (!samples || out)));
}
}

int the_orbit_game_fc_trajectory_read_parallel(const void* handle,const double* times,size_t samples,
    const int32_t* ids,size_t bodies,double meters,double* out,size_t capacity,uint8_t* kinds,size_t lanes) {
    if (!handle || !lanes || lanes>4 || (samples && !kinds) ||
        !window_buffers(times,samples,bodies,meters,out,capacity)) return 1;
    const WindowView view(*static_cast<const SealedTrajectory*>(handle));
    if (!view.valid(ids,bodies)) return 1;
    if (!samples) return 0;
    try {
        // One staging buffer for the whole transaction, including parallel reads.
        std::unique_ptr<double[]> staged(new double[samples*bodies*6]);
        std::unique_ptr<uint8_t[]> flags(new uint8_t[samples]);
        std::array<int,4> errors{};
        if (samples<lanes) lanes=1;
        auto run=[&](size_t i) noexcept {
            const size_t first=samples*i/lanes, n=samples*(i+1)/lanes-first;
            errors[i]=view.read(times+first,n,ids,bodies,meters,staged.get()+first*bodies*6,flags.get()+first);
        };
        if (lanes==1) run(0);
        else shared_pool().run(lanes,lanes,run);
        for (int error:errors) if (error) return error;
        if (bodies) std::copy_n(staged.get(),samples*bodies*6,out);
        std::copy_n(flags.get(),samples,kinds);
        return 0;
    } catch (...) { return 3; }
}

int the_orbit_game_fc_trajectory_read(const void* handle,const double* times,size_t samples,
    const int32_t* ids,size_t bodies,double meters,double* out,size_t capacity,uint8_t* kinds) {
    return the_orbit_game_fc_trajectory_read_parallel(handle,times,samples,ids,bodies,meters,out,capacity,kinds,1);
}

namespace {
bool valid_indices(const reb_simulation* sim,const int32_t* ids,size_t count) noexcept {
    const auto* ctx=context(sim);
    return ctx && WindowView(*sim,*ctx).valid(ids,count);
}
}
int the_orbit_game_fc_sample(reb_simulation* sim,const int32_t* ids,size_t count,double meters,double* out,size_t capacity) {
    if (count>capacity/6 || (count && !out) || !std::isfinite(meters) || meters<=0 ||
        !valid_indices(sim,ids,count)) return 1;
    auto* ctx=context(sim);
    Timer timer(ctx->diagnostics ? &ctx->metrics[15] : nullptr);
    if (ctx->diagnostics) { ++ctx->metrics[8]; ctx->metrics[9]+=count; }
    if (ctx->rail && !ctx->rail->sample(sim->t)) return 5;
    for (size_t i=0;i<count;++i) {
        double* row=out+6*i;
        if (ids[i]==THE_ORBIT_GAME_FC_PAIR_DELTA) {
            RelativePair{}.state(sim,ctx->pair.follower,row);
        } else if (ids[i]>=0) {
            ctx->pair.state(sim,ids[i],row);
        } else {
            const double* state=ctx->rail->states.data()+6*(-int64_t(ids[i])-2);
            std::copy(state,state+6,row);
        }
        for (size_t j=0;j<6;++j) {
            row[j]*=meters;
            if (!std::isfinite(row[j])) return 9;
        }
    }
    return 0;
}
int the_orbit_game_fc_trajectory_fill(const reb_simulation* sim,const void* sealed,const double* times,size_t samples,
    const int32_t* ids,size_t bodies,double meters,double* out,size_t capacity,uint8_t* kinds,
    size_t kind_capacity,int pair_frame) {
    if (!window_buffers(times,samples,bodies,meters,out,capacity) || (kinds && samples>kind_capacity) ||
        (pair_frame!=0 && pair_frame!=1)) return 1;
    if (sealed) {
        if (sim || pair_frame) return 1;
        const WindowView view(*static_cast<const SealedTrajectory*>(sealed));
        if (!view.valid(ids,bodies)) return 1;
        return view.read(times,samples,ids,bodies,meters,out,kinds);
    }
    auto* ctx=context(sim);
    if (!ctx || (pair_frame && !ctx->pair.active())) return 1;
    const WindowView view(*sim,*ctx);
    if (!view.valid(ids,bodies)) return 1;
    Timer timer(ctx->diagnostics ? &ctx->metrics[15] : nullptr);
    const int code=view.read(times,samples,ids,bodies,meters,out,kinds,pair_frame);
    if (!code && ctx->diagnostics) { ++ctx->metrics[8]; ctx->metrics[9]+=samples*bodies; }
    return code;
}

static int sample_window(const reb_simulation* sim,const double* times,size_t samples,
    const int32_t* ids,size_t bodies,double meters,double* out,size_t capacity,bool pair_frame) {
    if (!window_buffers(times,samples,bodies,meters,out,capacity)) return 1;
    try {
        std::unique_ptr<double[]> staged(new double[samples*bodies*6]);
        if (int code=the_orbit_game_fc_trajectory_fill(sim,nullptr,times,samples,ids,bodies,meters,
                staged.get(),capacity,nullptr,0,pair_frame)) return code;
        if (samples && bodies) std::copy_n(staged.get(),samples*bodies*6,out);
        return 0;
    } catch (...) { return 3; }
}
int the_orbit_game_fc_trajectory_sample(const reb_simulation* sim,const double* times,size_t samples,
    const int32_t* ids,size_t bodies,double meters,double* out,size_t capacity) {
    return sample_window(sim,times,samples,ids,bodies,meters,out,capacity,false);
}
int the_orbit_game_fc_trajectory_pair_frame(const reb_simulation* sim,const double* times,size_t samples,
    const int32_t* ids,size_t bodies,double meters,double* out,size_t capacity) {
    return sample_window(sim,times,samples,ids,bodies,meters,out,capacity,true);
}
int the_orbit_game_fc_batch(reb_simulation* sim,const double* times,size_t samples,const int32_t* ids,size_t bodies,
                  double meters,double* out,size_t capacity,size_t* completed) {
    if (!completed) return 1;
    *completed=0;
    if (!api.create || samples>8 || !valid_indices(sim,ids,bodies) || !std::isfinite(meters) || meters<=0 ||
        (samples && !times) || bodies>capacity/6 || (bodies && samples>capacity/(6*bodies)) ||
        (samples && bodies && !out)) return 1;
    double previous=sim->t;
    for (size_t i=0;i<samples;++i) {
        if (!std::isfinite(times[i]) || times[i]<previous) return 1;
        previous=times[i];
    }
    auto* ctx=context(sim);
    if (ctx->diagnostics) ++ctx->metrics[10];
    if (!samples) return 0;
    if (int code=the_orbit_game_fc_bind(sim,nullptr)) return code;
    Observer observer(sim,ctx);
    if (observer.error) return 11;
    try {
        // Output is unpublished until every advance AND sample succeeds.
        std::vector<double> staged(samples*bodies*6);
        Transaction transaction(sim,ctx);
        if (int code=transaction.save()) return code;
        for (size_t i=0;i<samples;++i) {
            int code=advance_unchecked(sim,ctx,times[i]);
            if (!code) code=the_orbit_game_fc_sample(sim,ids,bodies,meters,
                bodies ? staged.data()+6*bodies*i : nullptr,6*bodies);
            if (code) return transaction.rollback(code);
        }
        if (!staged.empty()) std::copy(staged.begin(),staged.end(),out);
        *completed=samples;
        return 0;
    } catch (const std::bad_alloc&) {
        return 3;
    }
}

#include "maneuver_session.h"
#include "flight_coast.h"
#include "groups.h"
#include "burn_variation.h"

int the_orbit_game_fc_display(const double* states,const int32_t* ids,size_t count,double g,double softening,
                    int32_t primary,unsigned flags,double* output,size_t capacity) {
    if (count>capacity/17 || count>std::numeric_limits<size_t>::max()/7 || (count && (!states || !ids || !output)) ||
        !flags || flags>3 || ((flags&1) && !api.orbit)) return 1;
    if (primary<0 || static_cast<size_t>(primary)>=count) primary=0;
    try {
        std::vector<size_t> sources;
        if (flags&2) {
            sources.reserve(count);
            for (size_t i=0;i<count;++i) if (states[7*i+6]>0) sources.push_back(i);
        }
        double eps=std::max(0.,softening),eps2=eps*eps;
        for (size_t i=0;i<count;++i) {
            const double* row=states+7*i;
            double* out=output+17*i;
            std::fill(out,out+17,0.);
            if (flags&1) {
                if (i!=static_cast<size_t>(primary)) display_orbit(api.orbit,row,states+7*primary,g,out);
            }
            if (flags&2) for (size_t j:sources) {
                if (ids[i]==ids[j]) continue;
                const double* source=states+7*j;
                double dx=source[0]-row[0],dy=source[1]-row[1],dz=source[2]-row[2];
                double r2=dx*dx+dy*dy+dz*dz+eps2;
                if (r2<=0) continue;
                double inv=1./(r2*std::sqrt(r2)),scale=g*source[6]*inv;
                out[14]+=scale*dx; out[15]+=scale*dy; out[16]+=scale*dz;
            }
        }
        return 0;
    } catch (...) { return 3; }
}
