#pragma once
// Included by flight_core.cpp to share the single vendored REBOUND function
// table, force callbacks and checked trajectory transactions.
namespace {
enum ExecutionState { Scheduled, Running, Completed, Failed, Aborted };
struct ExecutionSlot {
    PlanHandle plan, pending;
    double epoch, replacement, balance;
    int particle, status, cursor, burn;
    size_t event=0;
    bool replaced=false;
    explicit ExecutionSlot(const FCExecution& row)
        :plan(*static_cast<PlanHandle*>(row.plan)),
         pending(row.pending ? *static_cast<PlanHandle*>(row.pending) : nullptr),
         epoch(row.epoch), replacement(row.replacement), balance(row.balance),
         particle(row.particle), status(row.status), cursor(row.cursor), burn(row.burn) {}
    double next(double now) {
        double time=pending ? replacement : EventQueue::never;
        if (status<=Running) {
            const auto& events=plan->events;
            while (event<events.size() && epoch+events[event]<=now) ++event;
            if (event<events.size()) time=std::min(time,epoch+events[event]);
        }
        return time;
    }
};

class ManeuverSession {
    using Reset = decltype(&reb_simulation_reset_integrator);
    Reset reset;
    double meters;
    std::vector<ExecutionSlot> slots;
    EventQueue queue, starts;
    std::vector<int> burning;
    std::vector<int> due;
    std::vector<FCChange> changes;
    std::vector<FCNode> nodes;
    struct Kick { int slot; Vec delta; };
    std::vector<Kick> kicks;
    bool dirty=false;
    bool initial=true;
    bool reset_on_bind;
    double last=EventQueue::never;

    void change(int i,double t,int error=0) {
        const auto& x=slots[i];
        changes.push_back({t,x.balance,i,x.status,x.burn,x.replaced,error,x.cursor});
    }
    void sync(reb_simulation* sim,Context& ctx,bool impulse) {
        if (dirty || initial) {
            // Rebuild in stable slot order only on a force transition. Every
            // other window can walk the dense set without touching idle slots.
            ctx.burns.clear();
            burning.clear();
            for (size_t i=0;i<slots.size();++i) {
                const auto& x=slots[i];
                if (x.burn<0) continue;
                burning.push_back(int(i));
                ctx.burns.emplace_back(x.plan,x.particle,x.burn,x.epoch,meters);
            }
            if (ctx.force_specialization) ctx.prepared_burns=prepare_burns(ctx,ctx.burns);
        }
        if (dirty || impulse || reset_on_bind) {
            const auto gravity=sim->gravity;
            reset(sim);
            sim->gravity=ctx.rail ? reb_simulation::REB_GRAVITY_NONE : gravity;
            if (dirty || reset_on_bind) sim->dt=std::min(std::abs(sim->dt),1.);
        }
        if (dirty || initial || impulse || reset_on_bind) select_forces(sim,ctx);
        initial=reset_on_bind=false;
    }
    int node(Context& ctx,reb_simulation* sim,int i,int index,FCNode& n) {
        const auto& x=slots[i];
        const auto& s=x.plan->segments[index];
        n.time=sim->t; n.slot=i; n.segment=index; n.replaced=x.replaced;
        ctx.pair.state(sim,x.particle,n.state);
        for (auto& a:n.state) a*=meters;
        Vec d;
        if (int code=direction(ctx,sim,s,x.particle,meters,0,d)) return code;
        std::copy(d.begin(),d.end(),n.direction);
        if (s.data.frame) {
            int ref=s.data.reference;
            const auto& pair=ctx.pair;
            if (pair.active() && ((x.particle==pair.follower && ref==pair.anchor) ||
                                  (x.particle==pair.anchor && ref==pair.follower))) {
                RelativePair{}.state(sim,pair.follower,n.relative);
                for (auto& a:n.relative) a*=x.particle==pair.follower ? meters : -meters;
            } else {
                // direction() has already verified the reference and sampled the Rail.
                double row[6];
                if (ref>=0) pair.state(sim,ref,row);
                else std::copy_n(ctx.rail->states.data()+6*(-int64_t(ref)-2),6,row);
                for (int j=0;j<6;++j) n.relative[j]=n.state[j]-row[j]*meters;
            }
        }
        return 0;
    }
    void fail(int i,double t,int error) {
        auto& x=slots[i];
        x.status=error ? Failed : Aborted;
        x.pending.reset();
        if (x.burn>=0) dirty=true;
        x.burn=-1;
        starts.set(i,EventQueue::never);
        queue.set(i,EventQueue::never);
        change(i,t,error);
    }
    void settle(reb_simulation* sim,Context& ctx) {
        double t=sim->t;
        due.clear();
        kicks.clear();
        // Epoch-only transitions do not introduce an additional IAS15 stop.
        while (starts.next()<=t) {
            int i=starts.pop();
            slots[i].status=Running;
            change(i,t);
        }
        while (queue.next()<=t) due.push_back(queue.pop());
        if (!initial && last!=t) {
            for (int i:burning) {
                auto& x=slots[i];
                x.balance=x.plan->remaining(t,x.epoch,true);
                if (!std::binary_search(due.begin(),due.end(),i)) change(i,t);
            }
        }
        last=t;
        // No velocity is written while another spacecraft reads a direction.
        for (int i:due) {
            auto& x=slots[i];
            if (x.pending && x.replacement<=t) {
                x.plan=std::move(x.pending);
                x.epoch=x.replacement;
                x.balance=x.plan->fuel;
                x.replaced=true;
                x.status=Running;
                x.cursor=0; x.event=0;
                starts.set(i,EventQueue::never);
                if (x.burn>=0) dirty=true;
            }
            const auto& plan=*x.plan;
            bool fired=false;
            int error=0;
            const int count=static_cast<int>(plan.segments.size());
            while (x.cursor<count && x.epoch+plan.starts[x.cursor]<=t) {
                const auto& s=plan.segments[x.cursor];
                FCNode n{};
                error=node(ctx,sim,i,x.cursor,n);
                if (error) break;
                if (!s.data.kind) {
                    const Vec delta=times({n.direction[0],n.direction[1],n.direction[2]},s.data.dv/meters);
                    const auto& p=sim->particles[x.particle];
                    if (!std::isfinite(p.vx+delta[0]) || !std::isfinite(p.vy+delta[1]) ||
                        !std::isfinite(p.vz+delta[2])) { error=5; break; }
                    if (x.particle==ctx.pair.anchor) {
                        const auto& d=sim->particles[ctx.pair.follower];
                        if (!std::isfinite(d.vx-delta[0]) || !std::isfinite(d.vy-delta[1]) ||
                            !std::isfinite(d.vz-delta[2])) { error=5; break; }
                    }
                    kicks.push_back({i,delta});
                    fired=true;
                }
                nodes.push_back(n);
                ++x.cursor;
                // The only legal second start on this vessel is a burn
                // following its impulse. Observe that node on the right.
                if (fired) break;
            }
            if (error) {
                x.balance=plan.remaining(t,x.epoch,true);
                fail(i,t,error);
            }
        }
        for (const auto& kick:kicks) {
            const auto& x=slots[kick.slot];
            auto& p=sim->particles[x.particle];
            const auto& dv=kick.delta;
            if (x.particle==ctx.pair.anchor) {
                auto& d=sim->particles[ctx.pair.follower];
                d.vx-=dv[0]; d.vy-=dv[1]; d.vz-=dv[2];
            }
            p.vx+=dv[0]; p.vy+=dv[1]; p.vz+=dv[2];
        }
        for (int i:due) {
            auto& x=slots[i];
            if (x.status==Failed) continue;
            const auto& plan=*x.plan;
            x.balance=plan.remaining(t,x.epoch);
            if (size_t(x.cursor)<plan.starts.size() && x.epoch+plan.starts[x.cursor]==t) {
                FCNode n{};
                if (int code=node(ctx,sim,i,x.cursor,n)) { fail(i,t,code); continue; }
                nodes.push_back(n);
                ++x.cursor;
            }
            int active=x.cursor-1;
            if (active>=0 && (!plan.segments[active].data.kind || t>=plan.segments[active].end_at(x.epoch)))
                active=-1;
            if (x.burn!=active) {
                x.burn=active;
                dirty=true;
            }
            if (t>=x.epoch+plan.events.back()) x.status=Completed;
            queue.set(i,x.next(t));
            change(i,t);
        }
        sync(sim,ctx,!kicks.empty());
    }
    void begin() {
        changes.clear();
        nodes.clear();
        dirty=false;
    }
    void output(FCSessionBatch& out,bool event) const {
        out.next=queue.next();
        out.changes=changes.data(); out.change_count=changes.size();
        out.nodes=nodes.data(); out.node_count=nodes.size();
        out.event=event; out.force_changed=dirty;
    }
public:
    ManeuverSession(reb_simulation* sim,void* fn,double scale,const FCExecution* input,size_t count,bool force_reset)
        :reset(reinterpret_cast<Reset>(fn)), meters(scale), queue(count), starts(count), reset_on_bind(force_reset) {
        slots.reserve(count); changes.reserve(3*count); burning.reserve(count);
        nodes.reserve(2*count); due.reserve(count); kicks.reserve(count);
        for (size_t j=0;j<count;++j) {
            const auto& row=input[j];
            if (!row.plan || row.particle<0 || unsigned(row.particle)>=sim->N || !std::isfinite(row.epoch) ||
                row.status<Scheduled || row.status>Completed || !std::isfinite(row.balance) ||
                (row.pending && (!std::isfinite(row.replacement) || row.replacement<sim->t)))
                throw std::invalid_argument("session entry");
            auto& x=slots.emplace_back(row);
            int i=int(j);
            if (x.cursor<0 || size_t(x.cursor)>x.plan->segments.size() || x.burn < -1 ||
                (x.burn>=0 && (size_t(x.burn)>=x.plan->segments.size() || !x.plan->segments[x.burn].data.kind)))
                throw std::invalid_argument("session cursor");
            if (x.status==Scheduled) starts.set(i,x.epoch);
            if ((x.status<=Running && size_t(x.cursor)<x.plan->starts.size() &&
                 x.epoch+x.plan->starts[x.cursor]<=sim->t) || (x.pending && x.replacement==sim->t))
                queue.set(i,sim->t);
            else queue.set(i,x.next(sim->t));
        }
    }
    bool coasting() const {
        return !initial && burning.empty() && queue.next()==EventQueue::never && starts.next()==EventQueue::never;
    }
    int balances(double* out,size_t count) const noexcept {
        if (!out || !count || count!=slots.size()) return -1;
        if (initial || dirty || !nodes.empty() || burning.size()!=count || changes.size()!=count) return 0;
        for (size_t i=0;i<count;++i) {
            const auto& c=changes[i];
            if (c.slot!=static_cast<int>(i) || c.status!=Running || c.burn<0 || c.replaced || c.error)
                return 0;
        }
        for (size_t i=0;i<count;++i) out[i]=changes[i].balance;
        return 1;
    }
    double scale() const { return meters; }
    int abort(reb_simulation* sim,Context& ctx,int i,int error,FCSessionBatch& out) {
        if (i<0 || size_t(i)>=slots.size()) return 1;
        begin();
        fail(i,sim->t,error);
        sync(sim,ctx,false);
        output(out,false);
        return 0;
    }
    int step(reb_simulation* sim,Context& ctx,double target,bool record,
             const int32_t* ids,size_t count,double* left,size_t capacity,FCSessionBatch& out) {
        begin();
        // Binding and exact-output batches are synchronized at an already
        // accepted time. Trajectory consumers call this once per sealed window.
        if (target>sim->t && (initial || queue.next()<=sim->t)) return 1;
        while (sim->t<target) {
            const double stop=std::min(target,queue.next());
            int error=record ? the_orbit_game_fc_trajectory_advance(sim,stop) : the_orbit_game_fc_advance(sim,stop);
            if (!error) break;
            if (error>=10 || burning.empty() || (ctx.failed_particle<0 && error!=9)) {
                output(out,false);
                return error;
            }
            due.clear();
            for (int i:burning) if (error==9 || slots[i].particle==ctx.failed_particle) due.push_back(i);
            if (due.empty()) { output(out,false); return error; }
            for (int i:due) fail(i,sim->t,error);
            sync(sim,ctx,false);
        }
        const bool event=queue.next()==sim->t;
        if (event && count)
            if (int code=the_orbit_game_fc_sample(sim,ids,count,meters,left,capacity)) return code;
        settle(sim,ctx);
        output(out,event);
        return 0;
    }
};
bool valid_batch(const FCSessionBatch* out) {
    return out && out->version==1 && out->size==sizeof(FCSessionBatch);
}
}

int the_orbit_game_fc_session_bind(reb_simulation* sim,void* reset,double meters,const FCExecution* input,
                         size_t count,size_t stride,int reset_forces) {
    auto* ctx=context(sim);
    if (!ctx || !reset || !std::isfinite(meters) || meters<=0 || stride!=sizeof(FCExecution) ||
        count>sim->N || (count && !input) || !owned_forces(sim) || ctx->after) return 1;
    try {
        ctx->session=std::make_shared<ManeuverSession>(sim,reset,meters,input,count,reset_forces);
        return 0;
    } catch (const std::bad_alloc&) { return 3; } catch (...) { return 4; }
}
int the_orbit_game_fc_session_step(reb_simulation* sim,double target,int record,const int32_t* ids,
                         size_t count,double* left,size_t capacity,FCSessionBatch* out) {
    auto* ctx=context(sim);
    if (!ctx || !ctx->session || !valid_batch(out) || !std::isfinite(target) || target<sim->t ||
        count>262144 || count>capacity/6 || (count && (!ids || !left || !valid_indices(sim,ids,count)))) return 1;
    try { return ctx->session->step(sim,*ctx,target,record,ids,count,left,capacity,*out); }
    catch (...) { return 3; }
}
int the_orbit_game_fc_session_abort(reb_simulation* sim,int32_t slot,int32_t error,FCSessionBatch* out) {
    auto* ctx=context(sim);
    if (!ctx || !ctx->session || !valid_batch(out)) return 1;
    try { return ctx->session->abort(sim,*ctx,slot,error,*out); } catch (...) { return 3; }
}

int the_orbit_game_fc_session_balances(const reb_simulation* sim,double* balances,size_t count) {
    const auto* ctx=context(sim);
    if (!ctx || !ctx->session || ctx->stage) return -1;
    return ctx->session->balances(balances,count);
}

int the_orbit_game_fc_session_coast(reb_simulation* sim,const double* stops,size_t windows,
                         const double* times,size_t samples,const int32_t* ids,size_t columns,
                         double* rows,size_t capacity,uint8_t* kinds,size_t* written) {
    if (!written) return 1;
    *written=0;
    auto* ctx=context(sim);
    if (!ctx || !ctx->session || ctx->stage || ctx->after || !ctx->session->coasting() ||
        !stops || !windows || windows>8 || !columns || columns>262144 || samples>262144/columns ||
        samples>capacity/(columns*6) || (samples && (!times || !rows || !kinds)) ||
        !valid_indices(sim,ids,columns)) return 1;
    for (size_t i=0;i<windows;++i)
        if (!std::isfinite(stops[i]) || stops[i]<=(i ? stops[i-1] : sim->t)) return 1;
    for (size_t i=0;i<samples;++i)
        if (!std::isfinite(times[i]) || times[i]<(i ? times[i-1] : sim->t) || times[i]>stops[windows-1]) return 1;
    // The display grid never selects a stop. Yield at a sealed resource
    // boundary or after a short work interval so the worker can check cancellation.
    const auto deadline=std::chrono::steady_clock::now()+std::chrono::milliseconds(5);
    size_t left=0;
    for (size_t i=0;i<windows;++i) {
        double begin=sim->t;
        if (int code=the_orbit_game_fc_trajectory_advance(sim,stops[i])) return code;
        if (!(begin<sim->t && sim->t<=stops[i])) return 13;
        size_t right=left;
        while (right<samples && times[right]<=sim->t) ++right;
        if (right>left) {
            const size_t count=right-left;
            if (int code=the_orbit_game_fc_trajectory_fill(sim,nullptr,times+left,count,ids,columns,ctx->session->scale(),
                    rows+6*columns*left,6*columns*count,kinds+left,count,0)) return code;
        }
        left=right;
        if (sim->t<stops[i] || std::chrono::steady_clock::now()>=deadline) break;
    }
    *written=left;
    return 0;
}
