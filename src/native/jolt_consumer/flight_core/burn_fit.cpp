#include "burn_fit.h"
#include "plan.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>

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

double inner(const Vector& a,const Vector& b) {
    double result=0.;
    for (size_t i=0;i<dimension;++i) result+=a[i]*b[i];
    return result;
}

void rotate(Vector& a,Vector& b,double c,double s) {
    for (size_t i=0;i<dimension;++i) {
        const double x=a[i],y=b[i];
        a[i]=c*x-s*y;
        b[i]=s*x+c*y;
    }
}

// One-sided Jacobi SVD for at most six columns. Solving the normal
// equations would square the condition number and lose the 1e-9 cutoff.
// Zero-weight velocity rows give a minimum-norm, underdetermined flyby fit.
bool correction(Columns& jac,size_t width,const Vector& rhs,Vector& delta) {
    double largest=0.;
    Columns right{};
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

int cde2_fc_burn_timing(double mass,double isp,double thrust,double dv,double* out,size_t capacity) {
    double duration,centre;
    if (!out || capacity<2 || !timing(mass,isp,thrust,dv,duration,centre)) return invalid;
    out[0]=duration;
    out[1]=centre;
    return ok;
}

int cde2_fc_burn_schedule(const double* nodes,const double* vectors,size_t count,double mass,
        double dry,double thrust,double limit,double shift,int nose,double* out,size_t capacity) {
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
        row[0]=std::clamp(row[0],earliest,latest[i]);
        earliest=row[0]+row[1];
    }
    std::copy_n(rows,count*5,out);
    return ok;
}

int cde2_fc_burn_solve(const double* seed,size_t width,double scale,int has_timing,
        int match_velocity,FCFitEvaluate evaluate,double* out,size_t capacity) {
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
    int rounds=0;
    while (rounds<5) {
        if (norm3(error.data())<.001 && (!match_velocity || norm3(error.data()+3)<1.e-6)) break;
        Columns jac{};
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
