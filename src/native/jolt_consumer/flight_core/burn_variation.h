#pragma once
#include "burn_fit.h"

// Included by flight_core.cpp. The physical particle and its tangent
// particles exist only in the caller's disposable IAS15 simulation. Neither
// the normal Rail force loop nor the maneuver ledger sees any tangent rows.
namespace {
template<int N>
struct BurnArc {
    static_assert(N==6 || N==9);
    static constexpr bool steering=N==9;
    static constexpr size_t fields=steering ? 9 : 6;
    static constexpr size_t stride=fields+(fields-1)*N;
    double start, end, duration, flow;
    Vec left, right;
    const double *dstart, *dend;
    std::array<Vec,N> dleft{},dright{};
    std::array<double,N> dcos{};
    double cosine=1.,angle=0.,sine=0.;

    BurnArc(const double* row, double epoch, double thrust)
        :start(epoch+row[1]), end(epoch+row[2]), duration(row[2]-row[1]),
         flow(thrust/(Plan::g0*row[0])), left{row[3],row[4],row[5]}, right(left),
         dstart(row+fields), dend(dstart+N) {
        if constexpr (steering) {
            right={row[6],row[7],row[8]};
            cosine=std::clamp(dot(left,right),-1.,1.);
            if (cosine<=1.-1.e-10) {
                angle=std::acos(cosine);
                sine=std::sin(angle);
            }
        } else {
            duration=end-start;
        }
        for (int j=0;j<N;++j) {
            dleft[j]={dend[N+j],dend[2*N+j],dend[3*N+j]};
            if constexpr (steering) {
                dright[j]={dend[4*N+j],dend[5*N+j],dend[6*N+j]};
                dcos[j]=dot(dleft[j],right)+dot(left,dright[j]);
            }
        }
    }

    bool direction_at(double elapsed,Vec& axis,std::array<Vec,N>& derivatives) const noexcept {
        if constexpr (!steering) {
            axis=left;
            derivatives=dleft;
            return true;
        }
        // Match Segment::direction_at, including normalized linear interpolation
        // for coincident keys. Even a straight seed can have nonzero bend partials.
        const double f=std::clamp(elapsed/duration,0.,1.), g=1.-f;
        double u=g,v=f;
        Vec by_fraction=plus(right,times(left,-1.)),by_cosine{};
        if (angle>0.) {
            u=std::sin(g*angle)/sine;
            v=std::sin(f*angle)/sine;
            const double a=std::cos(g*angle), b=std::cos(f*angle);
            by_fraction=times(plus(times(left,-a),times(right,b)),angle/sine);
            // d[sin(k theta)/sin(theta)]/d cos(theta)
            const double du=(u*cosine-g*a)/(sine*sine);
            const double dv=(v*cosine-f*b)/(sine*sine);
            by_cosine=plus(times(left,du),times(right,dv));
        }
        axis=plus(times(left,u),times(right,v));
        const double length=std::hypot(axis[0],axis[1],axis[2]);
        if (!(length>1.e-14) || !std::isfinite(length)) return false;
        axis=times(axis,1./length);
        for (int j=0;j<N;++j) {
            // Differentiate f=(t-start)/(end-start) at a fixed IAS15 stage.
            // The velocity jumps at the two moving boundaries are separate.
            const double df=-(g*dstart[j]+f*dend[j])/duration;
            Vec d=plus(times(dleft[j],u),times(dright[j],v));
            d=plus(d,plus(times(by_fraction,df),times(by_cosine,dcos[j])));
            derivatives[j]=times(plus(d,times(axis,-dot(axis,d))),1./length);
        }
        return true;
    }
};

template<int N>
struct BurnVariation {
    // Share only the immutable mapping. Sampling and interpolation scratch
    // must not perturb the source context, including its diagnostics.
    Rail rail;
    double mass, thrust;
    double dm[N]{};
    const BurnArc<N>* active=nullptr;
    int error=0;

    BurnVariation(const Rail& source, double mass_, double thrust_)
        :rail(source,source.frame()), mass(mass_), thrust(thrust_) {}

    int acceleration(reb_simulation& sim) noexcept {
        auto& p=sim.particles[0];
        if (!rail.sample(sim.t)) return 5;
        // Differentiate the softened Rail force wrt spacecraft position.
        // Its symmetric 3x3 gradient is common to all columns.
        double ax=0,ay=0,az=0,xx=0,yy=0,zz=0,xy=0,xz=0,yz=0;
        for (size_t i=0;i<rail.indices.size();++i) {
            const double* s=rail.states.data()+6*rail.indices[i];
            const double x=s[0]-p.x,y=s[1]-p.y,z=s[2]-p.z;
            const double r2=x*x+y*y+z*z+rail.eps2;
            if (!(r2>0.) || !std::isfinite(r2)) return 9;
            const double inv=1./std::sqrt(r2);
            const double g=rail.mu[i]*inv*inv*inv, k=3.*g/r2;
            ax+=x*g; ay+=y*g; az+=z*g;
            xx+=k*x*x-g; yy+=k*y*y-g; zz+=k*z*z-g;
            xy+=k*x*y; xz+=k*x*z; yz+=k*y*z;
        }
        double m=mass,a=0.;
        Vec direction{};
        std::array<Vec,N> derivatives{};
        if (active) {
            const auto& b=*active;
            const double elapsed=sim.t>=b.end ? b.duration : std::max(0.,sim.t-b.start);
            if (!b.direction_at(elapsed,direction,derivatives)) return 9;
            m-=b.flow*elapsed;
            if (!(m>0.)) return 9;
            a=thrust/m;
            ax+=a*direction[0]; ay+=a*direction[1]; az+=a*direction[2];
        }
        if (!std::isfinite(ax) || !std::isfinite(ay) || !std::isfinite(az)) return 9;
        p.ax=ax; p.ay=ay; p.az=az;
        for (int j=0;j<N;++j) {
            auto& v=sim.particles[j+1];
            v.ax=xx*v.x+xy*v.y+xz*v.z;
            v.ay=xy*v.x+yy*v.y+yz*v.z;
            v.az=xz*v.x+yz*v.y+zz*v.z;
            if (active) {
                const auto& b=*active;
                // At a fixed stage time m = m_start - flow*(t-start).
                const double change=(dm[j]+b.flow*b.dstart[j])/m;
                v.ax+=a*(derivatives[j][0]-direction[0]*change);
                v.ay+=a*(derivatives[j][1]-direction[1]*change);
                v.az+=a*(derivatives[j][2]-direction[2]*change);
            }
            if (!std::isfinite(v.ax) || !std::isfinite(v.ay) || !std::isfinite(v.az)) return 9;
        }
        return 0;
    }

    static void forces(reb_simulation* sim) noexcept {
        auto& self=*static_cast<BurnVariation*>(sim->extras);
        if (!self.error) self.error=self.acceleration(*sim);
        if (self.error) sim->status=REB_STATUS_USER;
    }

    // Moving a switching time changes velocity sensitivity by the
    // pre-switch minus post-switch acceleration times the date derivative.
    void switch_at(reb_simulation& sim,const BurnArc<N>& arc,bool ignite) noexcept {
        active=ignite ? &arc : nullptr;
        const double* dt=ignite ? arc.dstart : arc.dend;
        if (!ignite) {
            mass-=arc.flow*arc.duration;
            for (int j=0;j<N;++j) dm[j]-=arc.flow*(arc.dend[j]-arc.dstart[j]);
        }
        const Vec change=times(ignite ? arc.left : arc.right,(ignite ? -thrust : thrust)/mass);
        for (int j=0;j<N;++j) {
            auto& v=sim.particles[j+1];
            v.vx+=change[0]*dt[j]; v.vy+=change[1]*dt[j]; v.vz+=change[2]*dt[j];
        }
        // Old interpolation coefficients straddle a force discontinuity.
        api.reset_ias15(&sim);
        sim.dt=std::min(std::abs(sim.dt),1.);
    }

    int advance(reb_simulation& sim,double target) noexcept {
        if (target==sim.t) return 0;
        if (!(sim.t+sim.dt>sim.t) || !std::isfinite(sim.dt)) return 9;
        // The group-only independent entry rejects N_var. Use ordinary
        // IAS15 on the prediction owner, and require an exact event epoch.
        const int status=api.integrate(&sim,target);
        if (error) return error;
        if (status) return 20+status;
        if (sim.t!=target) return 9;
        for (int j=0;j<N;++j)
            if (sim.var_config[j].lrescale!=0.) return 9;
        return 0;
    }
};

template<int N>
bool variation_scratch(const reb_simulation& sim) noexcept {
    if (sim.N!=N+1 || sim.N_var!=N || sim.N_var_config!=N || !sim.var_config || !sim.particles ||
        sim.extras || sim.extras_cleanup || sim.additional_forces || sim.force_is_velocity_dependent ||
        sim.heartbeat || sim.pre_timestep_modifications || sim.post_timestep_modifications ||
        sim.simulationarchive_filename || sim.display_data || sim.server_data ||
        sim.N_odes || sim.calculate_megno || sim.steps_done || sim.ri_ias15.N_allocated ||
        sim.status!=REB_STATUS_SUCCESS ||
        sim.exit_min_distance || sim.exit_max_distance || sim.exact_finish_time!=1 ||
        sim.integrator!=reb_simulation::REB_INTEGRATOR_IAS15 || sim.G!=0. ||
        sim.gravity!=reb_simulation::REB_GRAVITY_NONE || sim.collision!=reb_simulation::REB_COLLISION_NONE ||
        sim.boundary!=reb_simulation::REB_BOUNDARY_NONE || !std::isfinite(sim.ri_ias15.epsilon) ||
        !std::isfinite(sim.ri_ias15.min_dt) || sim.ri_ias15.min_dt<0. ||
        !std::isfinite(sim.t) || !std::isfinite(sim.dt) || sim.dt<=0.) return false;
    for (int j=0;j<=N;++j) {
        const auto& p=sim.particles[j];
        if (p.m!=0.) return false;
        for (double v:{p.x,p.y,p.z,p.vx,p.vy,p.vz})
            if (!std::isfinite(v) || (j && v!=0.)) return false;
        if (j) {
            const auto& c=sim.var_config[j-1];
            if (c.order!=1 || c.testparticle!=0 || c.index!=j || c.lrescale!=0.) return false;
        }
    }
    return true;
}
}

int the_orbit_game_fc_variation_api(void* reset) {
    if (!reset) return 1;
    try {
        std::lock_guard<std::mutex> guard(api_mutex);
        auto fn=reinterpret_cast<decltype(api.reset_ias15)>(reset);
        if (api.reset_ias15) return api.reset_ias15==fn ? 0 : 2;
        api.reset_ias15=fn;
        return 0;
    } catch (...) { return 3; }
}

namespace {
static_assert(BurnArc<6>::stride==FC_BURN_ARC_SIZE && 4+2*BurnArc<6>::stride==FC_BURN_PARAMETERS);
static_assert(BurnArc<9>::stride==FC_CURVE_ARC_SIZE && 4+2*BurnArc<9>::stride==FC_CURVE_PARAMETERS);

template<int N>
int propagate_burn_variation(const reb_simulation* source,reb_simulation* scratch,
                             const double* params,size_t count,double* output,size_t capacity) {
    constexpr size_t stride=BurnArc<N>::stride;
    constexpr size_t result_count=6*(1+N);
    const auto* ctx=context(source);
    if (!ctx || !ctx->rail || !owned_forces(source) || ctx->after || !ctx->burns.empty() ||
        source->G!=0. || source->N_var || source->N_odes || ctx->pair.active() ||
        source->integrator!=reb_simulation::REB_INTEGRATOR_IAS15 ||
        !scratch || scratch==source || !variation_scratch<N>(*scratch) || scratch->t!=source->t ||
        !params || count!=4+2*stride || !output || capacity<result_count || !api.integrate || !api.reset_ias15) return 1;
    for (size_t i=0;i<count;++i) if (!std::isfinite(params[i])) return 1;
    const double epoch=params[0],arrival=params[1],mass=params[2],thrust=params[3];
    if (epoch<scratch->t || arrival<=epoch || mass<=0. || thrust<=0.) return 1;
    const BurnArc<N> arcs[]={{params+4,epoch,thrust},{params+4+stride,epoch,thrust}};
    if (arcs[1].start<=arcs[0].end) return 1;
    double remaining=mass;
    for (const auto& arc:arcs) {
        if (!(arc.start>=epoch && arc.end>arc.start && arc.end<=arrival && arc.duration>0.) ||
            !(arc.flow>0.) || std::abs(dot(arc.left,arc.left)-1.)>1.e-12 ||
            std::abs(dot(arc.right,arc.right)-1.)>1.e-12 || arc.cosine< -1.+1.e-10) return 1;
        remaining-=arc.flow*arc.duration;
        if (!(remaining>0.)) return 1;
    }
    try {
        BurnVariation<N> variation(*ctx->rail,mass,thrust);
        struct Unbind {
            reb_simulation* sim;
            ~Unbind() { sim->additional_forces=nullptr; sim->extras=nullptr; }
        } unbind{scratch};
        scratch->extras=&variation;
        scratch->additional_forces=BurnVariation<N>::forces;
        for (const auto& arc:arcs) {
            if (int rc=variation.advance(*scratch,arc.start)) return rc;
            variation.switch_at(*scratch,arc,true);
            if (int rc=variation.advance(*scratch,arc.end)) return rc;
            variation.switch_at(*scratch,arc,false);
        }
        if (int rc=variation.advance(*scratch,arrival)) return rc;
        double result[result_count];
        for (int j=0;j<=N;++j) {
            const auto& p=scratch->particles[j];
            const double state[]={p.x,p.y,p.z,p.vx,p.vy,p.vz};
            for (int i=0;i<6;++i) {
                if (!std::isfinite(state[i])) return 9;
                result[j ? 6+i*N+j-1 : i]=state[i];
            }
        }
        std::copy_n(result,result_count,output);
        return 0;
    } catch (const std::bad_alloc&) { return 3; }
      catch (...) { return 4; }
}
}

int the_orbit_game_fc_burn_variation(const reb_simulation* source,reb_simulation* scratch,
                           const double* params,size_t count,double* output,size_t capacity) {
    return propagate_burn_variation<6>(source,scratch,params,count,output,capacity);
}

int the_orbit_game_fc_curve_variation(const reb_simulation* source,reb_simulation* scratch,
                            const double* params,size_t count,double* output,size_t capacity) {
    return propagate_burn_variation<9>(source,scratch,params,count,output,capacity);
}
