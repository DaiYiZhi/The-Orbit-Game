#include "burn_fit.h"
#include "plan.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include "curve_schedule.h"

namespace {
enum Status { ok, invalid, fuel, coverage, direction, cancelled, numerical };
constexpr size_t max_nodes=128;
constexpr size_t dimension=6;
using Vector=std::array<double,dimension>;
using Columns=std::array<Vector,dimension>;

bool timing(double mass,double isp,double thrust,double dv,double& duration,double& centre) {
    if (!(mass>0 && isp>0 && thrust>0 && dv>0) || !std::isfinite(dv) ||
        !std::isfinite(mass) || !std::isfinite(isp) || !std::isfinite(thrust)) return false;
    const double exhaust=isp*Plan::g0;
    const double ratio=dv/exhaust;
    const double fraction=-std::expm1(-ratio);
    duration=mass*fraction*exhaust/thrust;
    if (!std::isfinite(duration) || duration<=0.) return false;
    // Small delta-v would otherwise subtract two large, nearly equal reciprocals.
    centre=duration*(ratio<.001 ? .5+ratio/12.-ratio*ratio*ratio/720. : 1./fraction-1./ratio);
    return std::isfinite(centre);
}

template<size_t N>
double inner(const std::array<double,N>& a,const std::array<double,N>& b) {
    double result=0.;
    for (size_t i=0;i<N;++i) result+=a[i]*b[i];
    return result;
}

template<size_t N>
void rotate(std::array<double,N>& a,std::array<double,N>& b,double c,double s) {
    for (size_t i=0;i<N;++i) {
        const double x=a[i],y=b[i];
        a[i]=c*x-s*y;
        b[i]=s*x+c*y;
    }
}

// One-sided Jacobi SVD for at most six columns. Solving the normal
// equations would square the condition number and lose the 1e-9 cutoff.
// For a wider control space, apply the same rotations to the transpose.
template<size_t N>
bool orthogonalize(std::array<std::array<double,N>,dimension>& jac,size_t width,
                   Columns& right,double& largest) {
    for (size_t i=0;i<width;++i) {
        right[i][i]=1.;
        for (double x:jac[i]) {
            if (!std::isfinite(x)) return false;
            largest=std::max(largest,std::abs(x));
        }
    }
    if (largest==0.) return true;
    for (size_t i=0;i<width;++i)
        for (double& value:jac[i]) value/=largest;
    for (int sweep=0;sweep<64;++sweep) {
        bool changed=false;
        for (size_t i=0;i<width;++i) for (size_t j=i+1;j<width;++j) {
            const double aa=inner(jac[i],jac[i]),bb=inner(jac[j],jac[j]);
            // Negligible columns are safely below the relative singular cutoff.
            if (std::min(aa,bb)<1.e-30) continue;
            const double ab=inner(jac[i],jac[j]);
            if (std::abs(ab)<=8.*std::numeric_limits<double>::epsilon()*std::sqrt(aa*bb)) continue;
            const double tau=(bb-aa)/(2.*ab);
            const double tangent=std::copysign(1.,tau)/(std::abs(tau)+std::hypot(1.,tau));
            const double c=1./std::hypot(1.,tangent),s=tangent*c;
            rotate(jac[i],jac[j],c,s);
            rotate(right[i],right[j],c,s);
            changed=true;
        }
        if (!changed) break;
        if (sweep==63) return false;
    }
    return true;
}

bool correction(Columns& jac,size_t width,const Vector& rhs,Vector& delta) {
    double largest=0.;
    Columns right{};
    if (!orthogonalize(jac,width,right,largest)) return false;
    if (largest==0.) return true;
    double max_sq=0.;
    for (size_t i=0;i<width;++i) max_sq=std::max(max_sq,inner(jac[i],jac[i]));
    for (size_t i=0;i<width;++i) {
        const double sq=inner(jac[i],jac[i]);
        if (sq<=1.e-18*max_sq) continue;
        const double projection=inner(jac[i],rhs)/sq/largest;
        for (size_t j=0;j<width;++j) delta[j]+=right[i][j]*projection;
    }
    return std::all_of(delta.begin(),delta.end(),[](double x){return std::isfinite(x);});
}

bool finite(const Vector& v) {
    return std::all_of(v.begin(),v.end(),[](double x){ return std::isfinite(x); });
}

double norm3(const double* x) {
    return std::hypot(x[0],x[1],x[2]);
}
}

int the_orbit_game_fc_burn_timing(double mass,double isp,double thrust,double dv,double* out,size_t capacity) {
    double duration,centre;
    if (!out || capacity<2 || !timing(mass,isp,thrust,dv,duration,centre)) return invalid;
    out[0]=duration;
    out[1]=centre;
    return ok;
}

namespace {
// A two-burn derivative can use an interior interval or an outer bound
// (ignition at epoch, shutdown at arrival). A shared boundary couples burns.
struct Clamps {
    bool at_epoch=false,at_arrival=false;
};

int schedule(const double* nodes,const double* vectors,size_t count,double mass,
        double dry,double thrust,double limit,double shift,int nose,double* out,size_t capacity,Clamps* clamps) {
    if (!nodes || !vectors || !count || count>max_nodes || !out || count>capacity/5 ||
        !(dry>0 && mass>=dry && limit>=0) || !std::isfinite(shift) || (nose!=0 && nose!=1)) return invalid;
    double rows[max_nodes*5],latest[max_nodes];
    for (size_t i=0;i<count;++i) {
        const double start=nodes[2*i],isp=nodes[2*i+1];
        const double* vector=vectors+3*i;
        double* row=rows+5*i;
        // Extra precision keeps the magnitude close to Python's compensated hypot.
        const long double x=vector[0],y=vector[1],z=vector[2];
        const double dv=static_cast<double>(std::hypot(x,y,z));
        double centre;
        if (!std::isfinite(start) || start<0 || !timing(mass,isp,thrust,dv,row[1],centre)) return invalid;
        mass-=thrust*row[1]/(isp*Plan::g0);
        if (mass<dry-1.e-9) return fuel;
        if (!nose && dv<=1.e-14) return direction;
        row[0]=start-centre+(i==0 ? shift : 0.);
        const double factor=nose ? 0. : 1./dv;
        for (size_t j=0;j<3;++j) row[2+j]=vector[j]*factor;
    }
    // Reserve the full suffix before clamping any ignition. Preserve the
    // rounded upper bound even when subtracting a duration rounds upward.
    for (size_t i=count;i-->0;) {
        const double duration=rows[5*i+1];
        double start=limit-duration;
        if (start+duration>limit) start=std::nextafter(start,-INFINITY);
        latest[i]=start;
        limit=start;
    }
    double earliest=0.;
    for (size_t i=0;i<count;++i) {
        if (latest[i]<earliest) return coverage;
        auto* row=rows+5*i;
        if (clamps) {
            if (row[0]==earliest || row[0]==latest[i]) return numerical;
            if (i==0) {
                if (row[0]>latest[i]) return coverage;
                clamps->at_epoch=row[0]<earliest;
            } else {
                if (row[0]<earliest) return coverage;
                clamps->at_arrival=row[0]>latest[i];
            }
        }
        row[0]=std::clamp(row[0],earliest,latest[i]);
        earliest=row[0]+row[1];
    }
    std::copy_n(rows,count*5,out);
    return ok;
}
}

int the_orbit_game_fc_burn_schedule(const double* nodes,const double* vectors,size_t count,double mass,
        double dry,double thrust,double limit,double shift,int nose,double* out,size_t capacity) {
    return schedule(nodes,vectors,count,mass,dry,thrust,limit,shift,nose,out,capacity,nullptr);
}

int the_orbit_game_fc_burn_parameters(const double* nodes,const double* vectors,double mass,double dry,
        double thrust,double epoch,double arrival,double* out,size_t capacity) {
    constexpr size_t stride=FC_BURN_ARC_SIZE;
    constexpr double h=.002; // m/s, perturb the algebraic schedule only
    std::array<double,FC_BURN_PARAMETERS> result{epoch,arrival,mass,thrust};
    if (!nodes || !vectors || !out || capacity<result.size() || !std::isfinite(arrival) ||
        !(epoch>=0. && arrival>epoch && nodes[0]<nodes[2] && epoch+nodes[2]<=arrival)) return invalid;
    // Keep each direction probe within 1% of its vector magnitude.
    if (norm3(vectors)<=100*h || norm3(vectors+3)<=100*h) return direction;
    using Rows=std::array<double,10>;
    Clamps nominal;
    auto sample=[&](const double* x,Rows& rows,Clamps& clamps) {
        if (schedule(nodes,x,2,mass,dry,thrust,arrival-epoch,0.,0,rows.data(),rows.size(),&clamps))
            return false;
        rows[1]+=rows[0];
        rows[6]+=rows[5];
        // Check the actual absolute event times used by IAS15. Even a
        // positive relative interval can collapse at a large epoch.
        return (rows[0]==0. || epoch+rows[0]>epoch) && epoch+rows[0]<epoch+rows[1] &&
               epoch+rows[1]<epoch+rows[5] && epoch+rows[5]<epoch+rows[6] && epoch+rows[6]<=arrival;
    };
    Rows base;
    if (!sample(vectors,base,nominal)) return numerical;
    for (size_t i=0;i<2;++i) {
        result[4+i*stride]=nodes[2*i+1];
        std::copy_n(base.data()+5*i,5,result.data()+5+i*stride);
    }
    Vector x;
    std::copy_n(vectors,dimension,x.begin());
    for (size_t j=0;j<dimension;++j) {
        Rows plus,minus;
        auto probe=[&](double step,Rows& values) {
            x[j]=vectors[j]+step;
            Clamps branch;
            return x[j]!=vectors[j] && sample(x.data(),values,branch) &&
                   branch.at_epoch==nominal.at_epoch && branch.at_arrival==nominal.at_arrival;
        };
        if (!probe(h,plus) || !probe(-h,minus)) return numerical;
        x[j]=vectors[j];
        for (size_t i=0;i<2;++i) for (size_t k=0;k<5;++k) {
            // A shutdown pinned to arrival has exactly zero time derivative,
            // even if rounding down the start left a one-ULP coast.
            if (i==1 && k==1 && nominal.at_arrival) continue;
            const double d=(plus[5*i+k]-minus[5*i+k])/(2*h);
            if (!std::isfinite(d)) return numerical;
            result[4+i*stride+6+k*dimension+j]=d;
        }
    }
    std::copy(result.begin(),result.end(),out);
    return ok;
}

namespace {
struct MatchTolerance {
    double position, speed;
};

int solve(const double* seed,size_t width,double scale,int has_timing,int match_velocity,
        FCFitEvaluate evaluate,double* out,size_t capacity,const MatchTolerance* continuation,
        FCFitJacobian derivative=nullptr) {
    if (!seed || !width || width>dimension || !out || capacity<width+13 || !evaluate ||
        !std::isfinite(scale) || scale<1. || (has_timing!=0 && has_timing!=1) ||
        (match_velocity!=0 && match_velocity!=1)) return invalid;
    Vector x{},error{};
    std::copy_n(seed,width,x.begin());
    if (!finite(x)) return invalid;
    if (evaluate(x.data(),error.data())) return cancelled;
    if (!finite(error)) return numerical;
    const Vector initial=error;
    const double weight=1./scale;
    const size_t rows=match_velocity ? 6 : 3;
    auto cost=[&](const Vector& r) {
        const double p=norm3(r.data())*weight;
        return match_velocity ? std::hypot(p,norm3(r.data()+3)) : p;
    };
    constexpr int block=5;
    int rounds=0;
    while (rounds<2*block) {
        const double position=norm3(error.data());
        const double speed=match_velocity ? norm3(error.data()+3) : 0.;
        // The numerical early exit must also meet any tighter player limits.
        const bool within=!continuation ||
                (position<=continuation->position && speed<=continuation->speed);
        if (within && position<.001 && speed<1.e-6) break;
        // Reaching the boundary requires five strictly decreasing steps.
        // Continue in place with the accepted residual, without re-evaluating
        // the seed or losing the initial error used for the full-world check.
        if (rounds==block && within) break;
        Columns jac{};
        if (derivative) {
            double raw[dimension*dimension]{};
            const int status=derivative(x.data(),raw);
            if (status==1) {
                // A clipped schedule or a discrepant reference orbit is a
                // local failure. Stay on differences for the rest of the fit.
                derivative=nullptr;
            } else if (status) return cancelled;
            else {
                for (size_t k=0;k<rows;++k)
                    for (size_t j=0;j<width;++j)
                        jac[j][k]=raw[k*width+j]*(k<3 ? weight : 1.);
            }
        }
        if (!derivative) {
            for (size_t j=0;j<width;++j) {
                const double h=std::max(.001,std::abs(x[j])*1.e-6);
                for (double step:{h,-h}) {
                    Vector probe=x,value{};
                    probe[j]+=step;
                    const int status=evaluate(probe.data(),value.data());
                    if (status==1) continue;
                    if (status) return cancelled;
                    if (!finite(value)) return numerical;
                    for (size_t k=0;k<rows;++k)
                        jac[j][k]=(value[k]-error[k])/step*(k<3 ? weight : 1.);
                    break;
                }
            }
        }
        Vector rhs{},delta{};
        for (size_t i=0;i<rows;++i) rhs[i]=-error[i]*(i<3 ? weight : 1.);
        if (!correction(jac,width,rhs,delta)) return numerical;
        bool accepted=false;
        for (double gain:{1.,.5,.125}) {
            Vector probe=x,value{};
            for (size_t i=0;i<width;++i) probe[i]+=gain*delta[i];
            // A zero or rounded-away correction would propagate the same
            // trajectory up to three more times without changing its cost.
            if (probe==x) break;
            if (!finite(probe) || (has_timing && std::abs(probe[width-1])>scale)) continue;
            const int status=evaluate(probe.data(),value.data());
            if (status==1) continue;
            if (status) return cancelled;
            if (!finite(value)) return numerical;
            if (cost(value)<cost(error)) {
                x=probe; error=value; ++rounds; accepted=true;
                break;
            }
        }
        if (!accepted) break;
    }
    std::copy_n(x.begin(),width,out);
    std::copy(initial.begin(),initial.end(),out+width);
    std::copy(error.begin(),error.end(),out+width+6);
    out[width+12]=rounds;
    return ok;
}
}

int the_orbit_game_fc_burn_solve(const double* seed,size_t width,double scale,int has_timing,
        int match_velocity,FCFitEvaluate evaluate,double* out,size_t capacity) {
    return solve(seed,width,scale,has_timing,match_velocity,evaluate,out,capacity,nullptr);
}

int the_orbit_game_fc_burn_solve_match(const double* seed,size_t width,double scale,
        double position_tolerance_m,double speed_tolerance_m_s,
        FCFitEvaluate evaluate,double* out,size_t capacity) {
    return the_orbit_game_fc_burn_solve_variational(seed,width,scale,position_tolerance_m,speed_tolerance_m_s,
                                          nullptr,evaluate,out,capacity);
}

int the_orbit_game_fc_burn_solve_variational(const double* seed,size_t width,double scale,
        double position_tolerance_m,double speed_tolerance_m_s,FCFitJacobian derivative,
        FCFitEvaluate evaluate,double* out,size_t capacity) {
    if (width!=dimension || !std::isfinite(position_tolerance_m) || position_tolerance_m<0.
            || !std::isfinite(speed_tolerance_m_s) || speed_tolerance_m_s<0.) return invalid;
    const MatchTolerance tolerance{position_tolerance_m,speed_tolerance_m_s};
    return solve(seed,width,scale,0,1,evaluate,out,capacity,&tolerance,derivative);
}

namespace {
using Controls=std::array<double,9>;
using CurveRows=std::array<double,16>;
using CurveJacobian=std::array<Controls,dimension>;

// Solve J dx = -r in the minimum-norm sense. Orthogonalizing J^T
// keeps the rotation matrix at 6x6 and avoids forming J J^T.
bool curve_step(CurveJacobian& jac,const Vector& error,Controls& step) {
    Columns right{};
    double largest=0.;
    if (!orthogonalize(jac,dimension,right,largest) || !largest) return false;
    double maximum=0.;
    for (const auto& col:jac) maximum=std::max(maximum,inner(col,col));
    for (size_t i=0;i<dimension;++i) {
        const double sq=inner(jac[i],jac[i]);
        if (sq<=maximum*1.e-18) continue;
        const double alpha=-inner(right[i],error)/sq/largest;
        for (size_t j=0;j<step.size();++j) step[j]+=alpha*jac[i][j];
    }
    return std::isfinite(inner(step,step));
}
}

int the_orbit_game_fc_curve_solve(const double* base,size_t base_count,double position_tolerance_m,
        double speed_tolerance_m_s,FCFitEvaluate evaluate,double* out,size_t capacity) {
    return the_orbit_game_fc_curve_solve_variational(base,base_count,position_tolerance_m,speed_tolerance_m_s,
                                          nullptr,evaluate,out,capacity);
}

int the_orbit_game_fc_curve_solve_variational(const double* base,size_t base_count,double position_tolerance_m,
        double speed_tolerance_m_s,FCFitJacobian derivative,FCFitEvaluate evaluate,double* out,size_t capacity) {
    if (!base || base_count!=10 || !out || capacity<23 || !evaluate ||
        !(position_tolerance_m>=0.) || !std::isfinite(position_tolerance_m) ||
        !(speed_tolerance_m_s>=0.) || !std::isfinite(speed_tolerance_m_s)) return invalid;
    // The total duration already enforces both resource limits. Every
    // propagated trial, including derivative probes, stays on that surface.
    auto trial=[&](const Controls& x,CurveRows& plan,Vector& error) {
        if (the_orbit_game_fc_curve_schedule(base,base_count,x.data(),x.size(),plan.data(),plan.size())) return 1;
        const int status=evaluate(plan.data(),error.data());
        if (status) return status;
        return finite(error) ? 0 : -1;
    };
    const double scale=std::max(1.,base[2]);
    auto weighted=[&](Vector r) {
        for (size_t i=0;i<3;++i) r[i]/=scale;
        return r;
    };
    auto meets=[&](const Vector& r,double position,double speed) {
        return norm3(r.data())<=position && norm3(r.data()+3)<=speed;
    };
    Controls x{};
    CurveRows plan{};
    Vector error{};
    if (trial(x,plan,error)) return invalid;
    constexpr double h=1.e-7;
    constexpr int limit=18;
    int rounds=0;
    while (rounds<limit) {
        if (meets(error,std::min(position_tolerance_m,.01),std::min(speed_tolerance_m_s,1.e-5))) break;
        CurveJacobian jac{};
        if (derivative) {
            double raw[6*9]{};
            const int status=derivative(x.data(),raw);
            if (status==1) derivative=nullptr;
            else if (status) return cancelled;
            else {
                for (size_t k=0;k<dimension;++k)
                    for (size_t j=0;j<x.size();++j)
                        jac[k][j]=raw[k*x.size()+j]/(k<3 ? scale : 1.);
            }
        }
        for (size_t j=0;!derivative && j<x.size();++j) {
            for (double change:{h,-h}) {
                Controls probe=x;
                probe[j]+=change;
                CurveRows rows;
                Vector value;
                const int status=trial(probe,rows,value);
                if (status==1) continue;
                if (status) return cancelled;
                for (size_t k=0;k<dimension;++k)
                    jac[k][j]=(value[k]-error[k])/change/(k<3 ? scale : 1.);
                break;
            }
        }
        const Vector r=weighted(error);
        Controls step{};
        if (!curve_step(jac,r,step)) break;
        bool accepted=false;
        for (double gain:{1.,.5,.25,.125,.0625}) {
            Controls probe=x;
            for (size_t i=0;i<x.size();++i) probe[i]+=gain*step[i];
            if (probe==x) break;
            CurveRows rows;
            Vector value;
            const int status=trial(probe,rows,value);
            if (status==1) continue;
            if (status) return cancelled;
            const Vector next=weighted(value);
            if (inner(next,next)<inner(r,r)) {
                x=probe; plan=rows; error=value; ++rounds; accepted=true;
                break;
            }
        }
        if (!accepted) break;
    }
    if (!meets(error,position_tolerance_m,speed_tolerance_m_s)) return numerical;
    std::copy(plan.begin(),plan.end(),out);
    std::copy(error.begin(),error.end(),out+plan.size());
    out[22]=rounds;
    return ok;
}
