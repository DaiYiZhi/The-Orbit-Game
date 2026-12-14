#pragma once
// Included by flight_core.cpp to read the accepted IAS15 intervals directly.
// The caller excludes changing poses, rigid offsets and existing overlaps.
namespace {
struct CoastReview {
    std::vector<double> times, states;
    std::vector<uint8_t> mask;

    int check(reb_simulation* sim,Context& ctx,double start,double dt,
              const int32_t* ids,size_t bodies,const double* extents,
              const uint32_t* owners,bool& separated,uint64_t* sampled) {
        separated=false;
        const double stop=sim->t;
        if (!(stop>start) || !ctx.trajectory) return 13;
        const size_t max_epochs=262144/bodies;
        // Keep the exact grid arithmetic used by FlightWorld._window. More
        // complicated windows return to the ordinary chunked transaction.
        if (stop-start<=1. || ctx.trajectory->steps.size()>max_epochs) return 0;
        times.clear();
        times.push_back(start);
        times.push_back(stop);
        for (const auto& step:ctx.trajectory->steps)
            if (start<step.end && step.end<stop) times.push_back(step.end);
        for (double t=(std::floor(start/dt)+1.)*dt;t<stop;t+=dt) {
            if (!(t>start) || times.size()>=max_epochs) return 0;
            times.push_back(t);
        }
        const size_t count=size_t(std::ceil(stop-start));
        for (size_t i=1;i<count;++i) times.push_back(start+(stop-start)*i/count);
        std::sort(times.begin(),times.end());
        times.erase(std::unique(times.begin(),times.end()),times.end());
        if (times.size()>max_epochs) return 0;
        states.resize(times.size()*bodies*6);
        mask.resize((times.size()-1)*bodies);
        if (int code=the_orbit_game_fc_trajectory_fill(sim,nullptr,times.data(),times.size(),ids,bodies,
                1.,states.data(),states.size(),nullptr,0,ctx.pair.active())) return code;
        if (sampled) *sampled=wall_ns();
        if (int code=the_orbit_game_fc_sweep_candidates(states.data(),times.size(),bodies,extents,
                owners,mask.data(),mask.size())) return code;
        separated=std::none_of(mask.begin(),mask.end(),[](uint8_t v){return v!=0;});
        return 0;
    }
};
}

int the_orbit_game_fc_flight_coast(reb_simulation* sim,double target,double window,double knot_dt,
        int32_t anchor,double rebase_radius,const int32_t* ids,size_t bodies,
        const double* extents,const uint32_t* owners,size_t* completed,double* timings,size_t capacity) {
    if (!completed) return 1;
    *completed=0;
    auto* ctx=context(sim);
    if (!ctx || !ctx->session || !ctx->rail || ctx->stage || ctx->after ||
        !std::isfinite(target) || target<=sim->t || !(window>1. && window<=30.) ||
        !(knot_dt>0.) || !std::isfinite(knot_dt) || !(rebase_radius>0.) ||
        !std::isfinite(rebase_radius) || unsigned(anchor)>=sim->N || !extents || !owners ||
        !bodies || bodies>65536 || !WindowView(*sim,*ctx).valid(ids,bodies) ||
        (timings && capacity<16*4)) return 1;
    if (!ctx->session->coasting() || !ctx->burns.empty() || ctx->session->scale()!=1.) return 0;
    const auto session=ctx->session;
    const auto deadline=std::chrono::steady_clock::now()+std::chrono::milliseconds(6);
    CoastReview review;
    while (*completed<16 && target-sim->t>1.) {
        const double start=sim->t, end=std::min(target,start+window);
        const uint64_t t0=timings ? wall_ns() : 0;
        if (int code=the_orbit_game_fc_stage(sim)) return code;
        const uint64_t t1=timings ? wall_ns() : 0;
        uint64_t t2=0,t3=0;
        bool separated=false;
        int code=0;
        try {
            // No session transition or ledger write is permitted on this path.
            code=the_orbit_game_fc_trajectory_advance(sim,end);
            if (timings) t2=wall_ns();
            if (!code) code=review.check(sim,*ctx,start,knot_dt,ids,bodies,extents,owners,
                                         separated,timings ? &t3 : nullptr);
        } catch (...) { code=3; }
        if (code || !separated) {
            // Only this window is speculative. Restore its incoming trajectory
            // and cursor so the regular Jolt transaction can resolve candidates.
            const int rollback=the_orbit_game_fc_finish_stage(sim,0);
            ctx->session=session;
            return rollback ? rollback : code;
        }
        if (int result=the_orbit_game_fc_finish_stage(sim,1)) return result;
        if (timings) {
            double* row=timings+4*(*completed);
            row[0]=(t1-t0)*1.e-6; row[1]=(t2-t1)*1.e-6;
            row[2]=(t3-t2)*1.e-6; row[3]=(wall_ns()-t3)*1.e-6;
        }
        ++*completed;
        const auto& p=sim->particles[anchor];
        // Leave the actual FP64 threshold decision to the world owner.
        if (std::hypot(p.x,p.y,p.z)>=rebase_radius*(1.-1.e-12) ||
            sim->t<end || std::chrono::steady_clock::now()>=deadline) break;
    }
    return 0;
}
