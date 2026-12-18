#include "battle.hpp"

namespace combat {
Spread Spread::launch(const Row& ship,Quaternion pose,Vec3 direction,double speed,Precision precision) {
    const Vec3 right=unit(cross(direction,rotate(pose,{0.,1.,0.})),normal(direction));
    const Vec3 up=cross(right,direction);
    Spread spread;
    for (int j=0;j<2;++j) {
        const double sign=j==0?1.:-1.;
        for (int k=0;k<2;++k) {
            double theta=sign*(k==0?precision.az:precision.el);
            auto aim=direction*std::cos(theta)+(k==0?right:up)*std::sin(theta);
            spread.samples[2*k+j]=row(pos(ship),vel(ship)+aim*speed);
        }
        spread.samples[4+j]=row(pos(ship),vel(ship)+direction*(speed+sign*precision.speed));
    }
    return spread;
}
void Spread::append(std::vector<BodySpec>& bodies,const string& prefix) const {
    for (int j=0;j<6;++j) bodies.push_back(particle(prefix+"."+std::to_string(j),samples[j]));
}
void Spread::read(const State& flight,const string& prefix,std::size_t first) {
    for (int j=0;j<6;++j) {
        if (flight.ids.at(first+j)!=prefix+"."+std::to_string(j))
            throw std::logic_error("Unexpected packet sample ID");
        samples[j]=flight.rows.at(first+j);
    }
}
Cloud Spread::columns() const {
    Cloud result;
    for (int k=0;k<3;++k) result[k]=(pos(samples[2*k])-pos(samples[2*k+1]))*.5;
    return result;
}
namespace {
// Integrate the standard bivariate normal over an offset ellipse. The
// substitution x=cx+a*sin(theta) gives smooth endpoints. Only tails beyond
// nine standard deviations are truncated, not the lifetime of a packet.
double probability(double a,double b,double cx,double cy) {
    cx=std::abs(cx);cy=std::abs(cy);
    if (cx-a>=9. || cy-b>=9.) return 0.;
    if (std::hypot((cx+9.)/a,(cy+9.)/b)<=1.) return 1.;
    if (std::max(a,b)<.003) return .5*a*b*std::exp(-.5*(cx*cx+cy*cy));
    const double lo=std::asin(std::clamp((-9.-cx)/a,-1.,1.));
    const double hi=std::asin(std::clamp((9.-cx)/a,-1.,1.));
    constexpr int count=96;
    const double h=(hi-lo)/count;
    double sum=0.;
    for (int i=0;i<=count;++i) {
        const double theta=lo+i*h,x=cx+a*std::sin(theta),y=b*std::cos(theta);
        const double slice=.5*(std::erf((cy+y)/std::sqrt(2.))-std::erf((cy-y)/std::sqrt(2.)));
        sum+=(i==0||i==count?1:i%2?4:2)*std::exp(-.5*x*x)*slice*a*std::cos(theta);
    }
    return std::clamp(sum*h/(3.*std::sqrt(2.*pi)),0.,1.);
}

struct Symmetric {
    double xx=0.,xy=0.,yy=0.;
    void include(double x,double y) {xx+=x*x;xy+=x*y;yy+=y*y;}
    double angle() const {return .5*std::atan2(2.*xy,xx-yy);}
    double major() const {return std::sqrt(.5*(xx+yy+std::hypot(xx-yy,2.*xy)));}
    double root_det() const {return std::sqrt(std::max(0.,xx*yy-xy*xy));}
};
} // namespace

Projection project(const Cloud& columns,Vec3 target_size,Quaternion pose,Vec3 travel,Vec3 offset) {
    const Vec3 n=unit(travel),u=normal(n),v=cross(n,u);
    // Three independent firing errors are pushed through the actual orbits.
    // A 25 cm residual footprint keeps a focused or ideal gun nonsingular.
    Symmetric c{.0625,0.,.0625};
    for (auto& axis:columns) c.include(dot(axis,u),dot(axis,v));
    const double theta=c.angle();
    const Vec3 x=u*std::cos(theta)+v*std::sin(theta),y=v*std::cos(theta)-u*std::sin(theta);
    Projection result;
    result.major=c.major();
    result.minor=c.root_det()/result.major;
    result.axis1=x*result.major;
    result.axis2=y*result.minor;
    // Whiten the packet first. Rotate the actual projected hull ellipse in
    // this metric, retaining its aspect ratio and orientation, not a disk.
    Symmetric silhouette;
    for (int j=0;j<3;++j) {
        Vec3 body{};
        body[j]=.5*target_size[j];
        auto half=rotate(pose,body);
        silhouette.include(dot(half,x)/result.major,dot(half,y)/result.minor);
    }
    const double phi=silhouette.angle(),a=silhouette.major(),b=silhouette.root_det()/a;
    const double dx=dot(offset,x)/result.major,dy=dot(offset,y)/result.minor;
    result.area=pi*a*b*result.major*result.minor;
    const double co=std::cos(phi),si=std::sin(phi);
    result.fraction=probability(a,b,dx*co+dy*si,dy*co-dx*si);
    if (result.fraction>0.) {
        // Right singular vectors of the projected dispersion matrix. The
        // residual floor sets a minimum variance on these same two axes.
        Vec3 e{},f{};
        for (int j=0;j<3;++j) {
            e[j]=dot(columns[j],x);
            f[j]=dot(columns[j],y);
        }
        if (length(e)<1.e-10 && length(f)<1.e-10) {
            e={1.,0.,0.};f={0.,1.,0.};
        } else {
            e=unit(e,normal(unit(f)));
            f=unit(f-e*dot(e,f),normal(e));
        }
        result.footprint={e*co+f*si,f*co-e*si,dx*co+dy*si,dy*co-dx*si,a,b};
    }
    return result;
}

Row muzzle(const Ship& gunner,const Mount& gun,const State& s) {
    const auto k=gunner.slot;
    const auto& r=gunner.motion(s);
    const auto pose=s.orientations_xyzw[k];
    return row(pos(r)+rotate(pose,gun.position),
               vel(r)+rotate(pose,cross(s.angular_velocity_rad_s[k],gun.position)));
}

std::vector<Projection> forecast_clouds(const Environment& env,const State& s,const std::vector<CloudTrial>& trials) {
    std::vector<Coast> samples;
    samples.reserve(trials.size());
    for (const auto& trial:trials) {
        const auto& gun=*trial.mount;
        auto ship=muzzle(*trial.gunner,gun,s);
        const auto& pose=s.orientations_xyzw[trial.gunner->slot];
        const auto spread=Spread::launch(ship,pose,trial.aim.aim,gun.speed,gun.precision);
        Coast trace{trial.aim.seconds,{}};
        trace.rows.reserve(8);
        trace.rows.insert(trace.rows.end(),spread.samples.begin(),spread.samples.end());
        trace.rows.push_back(row(pos(ship),vel(ship)+trial.aim.aim*gun.speed));
        trace.rows.push_back(trial.target->motion(s));
        samples.push_back(std::move(trace));
    }
    propagate(env,s,samples);
    std::vector<Projection> out;
    out.reserve(trials.size());
    for (std::size_t i=0;i<trials.size();++i) {
        const auto& target=*trials[i].target;
        const auto& rows=samples[i].rows;
        Spread spread;
        std::copy_n(rows.begin(),6,spread.samples.begin());
        const auto& end=rows[6];
        const auto& other=rows[7];
        out.push_back(project(spread.columns(),target.fit.size,s.orientations_xyzw[target.slot],
            vel(end)-vel(other),pos(other)-pos(end)));
    }
    return out;
}

Projection forecast_cloud(const Environment& env,const Ship& gunner,const Mount& gun,const Ship& target,const State& s,const Solution& aim) {
    return forecast_clouds(env,s,{{&gunner,&gun,&target,aim}}).front();
}
} // namespace combat
