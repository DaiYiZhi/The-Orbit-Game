#include "flight_core.h"
#include "inertial_frame.h"
#include "plan.h"

namespace {
double norm(Vec a) noexcept { return std::hypot(a[0],a[1],a[2]); }
Vec minus(Vec a,Vec b) noexcept { return plus(a,times(b,-1)); }

// Universal-variable, zero-revolution transfer in the primary's inertial axes.
// 1 denotes a singular or unavailable solution, 2 denotes convergence failure.
int solve(Vec r,Vec target,Vec normal,double dt,double mu,Vec& departure,Vec& arrival) noexcept {
    const double r1=norm(r), r2=norm(target);
    if (!(r1>0 && r2>0 && dt>0 && mu>0 && norm(normal)>0)) return 1;
    const double cosine=dot(r,target)/(r1*r2);
    if (std::abs(cosine)>=1.-1.e-12) return 1;
    const double a=std::copysign(std::sqrt(r1*r2*(1+cosine)),dot(cross(r,target),normal));
    double y=0;
    auto evaluate=[&](double z) {
        const double w=std::sqrt(std::abs(z));
        double c2,c3;
        if (std::abs(z)<1.e-5) { c2=.5-z/24+z*z/720; c3=1./6-z/120+z*z/5040; }
        else if (z<0) { c2=(1-std::cosh(w))/z; c3=(std::sinh(w)-w)/(w*z); }
        else { double s=std::sin(w/2); c2=2*s*s/z; c3=(w-std::sin(w))/(w*z); }
        y=r1+r2+a*(z*c3-1)/std::sqrt(c2);
        if (y<=0) return 0.;
        return (std::pow(y/c2,1.5)*c3+a*std::sqrt(y))/std::sqrt(mu);
    };
    constexpr double pi=3.14159265358979323846;
    double low=-4, high=4*pi*pi, t=0;
    while (evaluate(low)>dt) {
        low*=2;
        if (low < -16384) return 1;
    }
    for (unsigned j=0;j<64;++j) {
        double mid=(low+high)/2;
        t=evaluate(mid);
        if (std::abs(t-dt)<1.e-10) break;
        if (t<dt) low=mid;
        else high=mid;
    }
    if (!(y>0 && std::abs(t-dt)<=1.e-5)) return 2;
    double g=a*std::sqrt(y/mu);
    departure=times(minus(target,times(r,1-y/r1)),1/g);
    arrival=times(minus(times(target,1-y/r2),r),1/g);
    return std::isfinite(norm(departure)) && std::isfinite(norm(arrival)) ? 0 : 2;
}
Vec read3(const double* row) noexcept { return {row[0],row[1],row[2]}; }
int estimate(const double* initial,const double* final,double seconds,double mu,double radius,
             double clearance,const double* terminal,double* out) noexcept {
    const Vec r=read3(initial), v=read3(initial+3), target=read3(final), speed=read3(final+3);
    const auto normal=cross(r,v);
    Vec radial=target;
    if (!normalize(radial)) return 1;
    Vec offset=times(radial,radius+clearance), a{}, b{};
    if (!terminal) for (int i=0;i<3;++i) {
        if (int code=solve(r,plus(target,offset),normal,seconds,mu,a,b)) return code;
        Vec rel=minus(b,speed);
        if (norm(rel)<1.e-8) break;
        normalize(rel);
        Vec axis=clearance>0 ? minus(radial,times(rel,dot(radial,rel))) : times(rel,-1);
        if (norm(axis)<1.e-8) axis=cross(target,speed);
        if (!normalize(axis)) return 1;
        offset=times(axis,radius+clearance);
    }
    if (int code=solve(r,plus(target,offset),normal,seconds,mu,a,b)) return code;
    const auto rel=minus(b,speed);
    const auto first=minus(a,v), second=terminal ? minus(read3(terminal),rel) : Vec{};
    std::copy(first.begin(),first.end(),out);
    std::copy(second.begin(),second.end(),out+3);
    std::copy(offset.begin(),offset.end(),out+6);
    out[9]=norm(rel);
    return 0;
}

// Match the high-accuracy norm used by the editor's math.hypot. Keep the
// existing Lambert solve and all orbital states in binary64.
double magnitude(Vec v) noexcept {
    return static_cast<double>(std::hypot(static_cast<long double>(v[0]),v[1],v[2]));
}

double periapsis_altitude(Vec r,Vec v,double mu,double primary_radius) noexcept {
    const double distance=magnitude(r);
    if (!distance) return -primary_radius;
    const double h=magnitude(cross(r,v));
    const double p=h*(h/mu);
    // Compensate the sum of the three rounded products on near-circular
    // orbits. This form is well-defined for both radial and parabolic arcs.
    const double radial=FrameScalar::sum(r[0]*v[0],r[1]*v[1]).add({r[2]*v[2],0.}).hi/distance;
    const double e=std::hypot(p/distance-1.,radial*(h/mu));
    return p/(1.+e)-primary_radius;
}

enum WindowStatus : int32_t { Estimate=0, NoSolution=1, Failed=2, Surface=3, Budget=4, Order=5, Coverage=6 };
enum WindowParameter { Mu, Radius, Clearance, PrimaryRadius, Extent, Isp, Mass, Fuel, Limit, ParameterCount };

int32_t window_cell(const double* start,const double* end,const double* params,
                    const double* terminal,double* out) noexcept {
    if (end[0]<=start[0]) return Order;
    if (!start[1] || !end[1]) return Coverage;
    const double* initial=start+2;
    const double* final=end+2;
    const int code=estimate(initial,final,end[0]-start[0],params[Mu],params[Radius],
                            params[Clearance],terminal,out);
    if (code) return code==1 ? NoSolution : Failed;
    const Vec first=read3(out),second=read3(out+3);
    // A point primary and point craft preserve the original budget-only scan.
    if (params[PrimaryRadius]>0. || params[Extent]>0.) {
        double altitude=periapsis_altitude(read3(initial),plus(read3(initial+3),first),
                                          params[Mu],params[PrimaryRadius]);
        if (!std::isfinite(altitude)) return Failed;
        if (terminal) {
            // Matching velocity may put the destination orbit below the surface
            // even when the entire transfer conic passes the clearance criterion.
            const double after=periapsis_altitude(plus(read3(final),read3(out+6)),
                              plus(read3(final+3),read3(terminal)),params[Mu],params[PrimaryRadius]);
            if (!std::isfinite(after)) return Failed;
            altitude=std::min(altitude,after);
        }
        out[12]=altitude;
        if (altitude<=params[Extent]) return Surface;
    }
    out[10]=magnitude(first);
    out[11]=terminal ? magnitude(second) : 0.;
    out[13]=out[10]+out[11];
    out[14]=-std::expm1(-out[13]/(params[Isp]*Plan::g0))*params[Mass];
    if (!std::isfinite(out[9]) || !std::isfinite(out[13]) || !std::isfinite(out[14])) return Failed;
    return out[13]>params[Limit] || out[14]>params[Fuel] ? Budget : Estimate;
}

bool valid_endpoint(const double* row) noexcept {
    if (!std::isfinite(row[0]) || (row[1]!=0. && row[1]!=1.)) return false;
    if (row[1]) for (int j=2;j<8;++j) if (!std::isfinite(row[j])) return false;
    return true;
}
}

int cde2_fc_lambert_row(const double* states,size_t count,double mu,double radius,double clearance,
                         const double* terminal,double* output,size_t capacity,int32_t* status) {
    if (count>21 || !states || !output || !status || capacity<10*count ||
        !std::isfinite(mu) || !std::isfinite(radius) || !std::isfinite(clearance)) return 1;
    if (terminal) for (size_t j=0;j<3;++j) if (!std::isfinite(terminal[j])) return 1;
    for (size_t i=0;i<count;++i) {
        const double* row=states+13*i;
        status[i]=estimate(row,row+6,row[12],mu,radius,clearance,terminal,output+10*i);
    }
    return 0;
}

int cde2_fc_min_periapsis(const double* states,size_t count,double mu,double primary_radius,
                          double* minimum) {
    if (!states || !minimum || !count || count>128 || !std::isfinite(mu) || mu<=0. ||
        !std::isfinite(primary_radius) || primary_radius<0.) return 1;
    double best=0.;
    for (size_t i=0;i<count;++i) {
        const double* row=states+12*i;
        const Vec r=minus(read3(row),read3(row+6));
        const Vec v=minus(read3(row+3),read3(row+9));
        for (int j=0;j<3;++j) if (!std::isfinite(r[j]) || !std::isfinite(v[j])) return 9;
        const double altitude=periapsis_altitude(r,v,mu,primary_radius);
        if (!std::isfinite(altitude)) return 9;
        if (!i || altitude<best) best=altitude;
    }
    *minimum=best;
    return 0;
}

// Read-only window, in SI. Departures[count] and arrival are rows of eight
// doubles: epoch, covered (0/1), position[3], velocity[3]. Parameters are
// mu, combined hull radii, requested clearance, primary radius, ship extent,
// Isp, wet mass, available fuel and delta-v limit. A null terminal is a flyby
// or first contact. A non-null vector specifies the final relative velocity.
// Per-cell output is the ten Lambert fields plus two magnitudes, minimum
// periapsis altitude, total delta-v and fuel. Status has count entries.
int cde2_fc_window_row(const double* departures,size_t count,const double* arrival,const double* params,
                       const double* terminal,double* output,size_t capacity,int32_t* status) {
    if (!count || count>21 || !departures || !arrival || !params || !output || !status ||
        capacity<15*count || !valid_endpoint(arrival)) return 1;
    for (size_t i=0;i<count;++i) if (!valid_endpoint(departures+8*i)) return 1;
    for (int k=0;k<ParameterCount;++k) if (!std::isfinite(params[k]) || params[k]<0.) return 1;
    if (!params[Mu] || !params[Isp] || !params[Mass]) return 1;
    if (terminal) for (int k=0;k<3;++k) if (!std::isfinite(terminal[k])) return 1;
    for (size_t i=0;i<count;++i) {
        double* cell=output+15*i;
        std::fill_n(cell,15,0.);
        status[i]=window_cell(departures+8*i,arrival,params,terminal,cell);
    }
    return 0;
}
