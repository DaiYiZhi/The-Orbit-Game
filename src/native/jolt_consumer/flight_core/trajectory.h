#pragma once
#include <array>
#include <vector>
#include <cstring>

// At most one sealed window plus one staged window: <=32 MiB in total.
// This cache is NOT serialized and never owns an integrator or fuel ledger.
struct TrajectoryStep {
    double begin=0, end=0, dt=0;
    // x,v,a,csx,csv,b0..b6, exact endpoint; all in simulation units.
    std::vector<std::array<double,42>> rows;
    // For multiple epochs on the same accepted step, the two divisions
    // per coefficient depend only on the body. Keep this scratch on the
    // caller's stack; never grow or mutate the retained trajectory.
    using Terms = std::array<std::array<double,2>,21>;
    static std::array<double,2> term(double b,int k) noexcept {
        return {b/double((k+2)*(k+3)),b/double(k+2)};
    }
    Terms terms(size_t body) const noexcept {
        Terms result;
        for (int k=0;k<7;++k) for (int j=0;j<3;++j)
            result[3*k+j]=term(rows[body][15+3*k+j],k);
        return result;
    }
    void sample(size_t body,double t,double* out) const noexcept {
        evaluate(body,t,out,nullptr);
    }
    void evaluate(size_t body,double t,double* out,const Terms* prepared) const noexcept {
        const auto& d=rows[body];
        if (t==begin) { for (int j=0;j<6;++j) out[j]=d[j]; return; }
        if (t==end) { for (int j=0;j<6;++j) out[j]=d[36+j]; return; }
        const double u=(t-begin)/dt;
        for (int j=0;j<3;++j) {
            double x=0,v=0;
            for (int k=6;k>=0;--k) {
                const auto c=prepared ? (*prepared)[3*k+j] : term(d[15+3*k+j],k);
                x=x*u+c[0];
                v=v*u+c[1];
            }
            out[j]=d[j]+(((x*u+d[6+j]/2.)*dt*u+d[3+j])*dt*u-d[9+j]);
            out[3+j]=d[3+j]+((v*u+d[6+j])*dt*u-d[12+j]);
        }
    }
};
struct Trajectory {
    static constexpr size_t MAX_BYTES=16*1024*1024;
    static constexpr size_t MAX_STEPS=4096;
    std::vector<TrajectoryStep> steps;
    size_t bytes=0;
    size_t max_bytes=MAX_BYTES;
    int error=0;
    bool stopped=false;
    double resume_dt=0;
    static int observe(const reb_simulation* sim,const reb_ias15_trajectory_step* input,int phase,void* user) noexcept {
        auto& self=*static_cast<Trajectory*>(user);
        if (self.error) return 1;
        try {
            // Include vector spare capacity and its transient reallocation.
            const size_t cost=3*sizeof(TrajectoryStep)+size_t(input->count)*sizeof(std::array<double,42>);
            if (!phase) {
                if (input->count<0 || size_t(input->count)!=sim->N || cost>self.max_bytes-self.bytes) {
                    self.error=12; return 1;
                }
                TrajectoryStep step;
                step.begin=input->t; step.dt=input->dt; step.end=input->t+input->dt;
                step.rows.resize(input->count);
                for (int i=0;i<input->count;++i) {
                    int index=input->map[i];
                    if (index<0 || size_t(index)>=sim->N) { self.error=12; return 1; }
                    auto& row=step.rows[index];
                    for (int j=0;j<3;++j) {
                        size_t k=3*i+j;
                        row[j]=input->x[k]; row[3+j]=input->v[k]; row[6+j]=input->a[k];
                        row[9+j]=input->cx[k]; row[12+j]=input->cv[k];
                        for (int b=0;b<7;++b) row[15+3*b+j]=input->b[b][k];
                    }
                }
                self.steps.push_back(std::move(step));
                self.bytes+=cost;
            } else {
                auto& step=self.steps.back();
                step.end=sim->t;
                for (unsigned i=0;i<sim->N;++i) {
                    const auto& p=sim->particles[i];
                    auto& d=step.rows[i];
                    d[36]=p.x; d[37]=p.y; d[38]=p.z; d[39]=p.vx; d[40]=p.vy; d[41]=p.vz;
                    for (double value:d) if (!std::isfinite(value)) { self.error=9; return 1; }
                }
                // The next call resumes from this accepted state, independent
                // of sample requests, query order, and display cache eviction.
                self.stopped=self.steps.size()>=MAX_STEPS || cost>self.max_bytes-self.bytes;
                self.resume_dt=sim->dt;
            }
            return self.stopped;
        } catch (const std::bad_alloc&) { self.error=3; return 1; }
    }
    const TrajectoryStep* at(double t) const noexcept {
        auto it=std::lower_bound(steps.begin(),steps.end(),t,
            [](const TrajectoryStep& step,double value){ return step.end<value; });
        return it!=steps.end() && t>=it->begin && t<=it->end ? &*it : nullptr;
    }
    // Sorted grids visit each step once. A backwards query must still return
    // the earliest covering step at a shared endpoint, as lower_bound does.
    const TrajectoryStep* locate(double t, size_t& cursor) const noexcept {
        if (cursor && steps[cursor-1].end >= t) {
            const auto* step=at(t);
            if (step) cursor=static_cast<size_t>(step-steps.data());
            return step;
        }
        while (cursor<steps.size() && steps[cursor].end<t) ++cursor;
        return cursor<steps.size() && steps[cursor].begin<=t ? &steps[cursor] : nullptr;
    }
};
