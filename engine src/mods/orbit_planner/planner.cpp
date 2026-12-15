// Initial guesses use two-body arcs. All endpoint residuals come from public
// SDK Rail worlds. The application makes the separate authoritative review.
#include "mission.hpp"
#include <algorithm>
#include <cmath>
#include <map>
#include <set>
#include <stdexcept>

namespace orbit_planner {
namespace {
constexpr double pi=3.14159265358979323846;
constexpr double G=6.67430e-11;
constexpr double day=86400.;
void check(bool ok,const char* what) {
    if (!ok) throw std::invalid_argument(what);
}
Vec3 add(Vec3 a,Vec3 b) {
    return {a[0]+b[0],a[1]+b[1],a[2]+b[2]};
}
Vec3 sub(Vec3 a,Vec3 b) {
    return {a[0]-b[0],a[1]-b[1],a[2]-b[2]};
}
Vec3 mul(Vec3 a,double k) { return {k*a[0],k*a[1],k*a[2]}; }
double dot(Vec3 a,Vec3 b) { return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]; }
Vec3 cross(Vec3 a,Vec3 b) {
    return {a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]};
}
double length(Vec3 a) { return std::hypot(a[0],a[1],a[2]); }
Vec3 unit(Vec3 a) {
    const double x=length(a);
    check(x>1.e-12 && std::isfinite(x),"Degenerate transfer vector");
    return mul(a,1./x);
}
Vec3 pos(Row a) { return {a[0],a[1],a[2]}; }
Vec3 vel(Row a) { return {a[3],a[4],a[5]}; }
Row row(Vec3 r,Vec3 v={}) { return {r[0],r[1],r[2],v[0],v[1],v[2]}; }
Row relative(Row a,Row b) { return row(sub(pos(a),pos(b)),sub(vel(a),vel(b))); }

// Two-body asymptotic departure at the actual parking radius.
Vec3 escape(Vec3 r,Vec3 excess,double mu) {
    const auto u=unit(r),s=unit(excess);
    const double speed=length(excess),c=dot(u,s),g=mu/length(r);
    const auto plane=sub(s,mul(u,c));
    const double q=length(plane);
    const double vt=.5*(speed*q+std::hypot(speed*q,2.*std::sqrt(g*(1.-c))));
    check(vt>0.,"Invalid escape geometry");
    return add(mul(u,speed*c+g*q/vt),mul(unit(plane),vt));
}
} // namespace

Arc lambert(Vec3 a, Vec3 b, Vec3 normal,double seconds,double mu) {
    const double r=length(a),s=length(b),c=dot(a,b)/(r*s);
    check(seconds>0. && mu>0. && std::abs(c)<1.-1.e-12 && length(normal)>0.,"Singular Lambert transfer");
    const double A=std::copysign(std::sqrt(r*s*(1.+c)),dot(cross(a,b),normal));
    auto evaluate=[&](double z,double& y) {
        double C=.5-z/24.+z*z/720.,S=1./6.-z/120.+z*z/5040.;
        if (std::abs(z)>=1.e-5) {
            const double w=std::sqrt(std::abs(z));
            if (z<0.) { C=(1.-std::cosh(w))/z; S=(w-std::sinh(w))/(w*z); }
            else { C=2.*std::pow(std::sin(w/2.),2)/z; S=(w-std::sin(w))/(w*z); }
        }
        y=r+s+A*(z*S-1.)/std::sqrt(C);
        return y>0. ? (std::pow(y/C,1.5)*S+A*std::sqrt(y))/std::sqrt(mu) : 0.;
    };
    double lo=-4.,hi=4.*pi*pi,y=0.,time=0.;
    while (evaluate(lo,y)>seconds) {
        lo*=2.;
        check(lo>=-16384.,"Unbounded Lambert time");
    }
    for (int i=0;i<72;++i) {
        const double mid=(lo+hi)*.5;
        time=evaluate(mid,y);
        if (std::abs(time-seconds)<1.e-10) break;
        if (time<seconds) lo=mid; else hi=mid;
    }
    check(y>0. && std::abs(time-seconds)<=std::max(1.e-5,seconds*1.e-10),"Lambert did not converge");
    const double g=A*std::sqrt(y/mu);
    return {mul(sub(b,mul(a,1.-y/r)),1./g),mul(sub(mul(b,1.-y/s),a),1./g)};
}

Row correction(Matrix matrix, Row residual, int n) {
    check(n>=1 && n<=6,"Invalid differential correction size");
    for (int j=0; j<n; ++j) {
        int pivot=j;
        for (int i=j+1; i<n; ++i)
            if (std::abs(matrix[i][j])>std::abs(matrix[pivot][j])) pivot=i;
        std::swap(matrix[pivot],matrix[j]);
        std::swap(residual[pivot],residual[j]);
        const auto d=matrix[j][j];
        check(std::abs(d)>1.e-12,"Singular transfer correction");
        for (int k=j; k<n; ++k) matrix[j][k]/=d;
        residual[j]/=d;
        for (int i=0; i<n; ++i) {
            if (i==j) continue;
            const auto factor=matrix[i][j];
            for (int k=j; k<n; ++k) matrix[i][k]-=factor*matrix[j][k];
            residual[i]-=factor*residual[j];
        }
    }
    return residual;
}

namespace {
struct Leg {
    std::string id;
    double at{};
    Vec3 incoming{}, outgoing{};
};
struct Route {
    double departure{}, cost{};
    Vec3 initial{};
    std::vector<Leg> legs;
};

// Incoming Kepler hyperbola. Orient the deflection toward the outgoing
// Lambert excess for flybys. The integrated trajectory determines the turn.
struct Approach {
    Vec3 radial,tangent,plane;
    double a,e,speed;
    Approach(const Leg& leg,double mu,double radius) {
        speed=length(leg.incoming);
        a=mu/(speed*speed);
        e=1.+radius/a;
        const auto s=unit(leg.incoming);
        auto side=sub(mul(s,dot(leg.outgoing,s)),leg.outgoing);
        if (length(side)<1.e-7) side=cross(s,std::abs(s[2])<.9 ? Vec3{0.,0.,1.} : Vec3{1.,0.,0.});
        radial=add(mul(s,1./e),mul(unit(side),std::sqrt(1.-1./(e*e))));
        tangent=unit(sub(s,mul(radial,1./e)));
        plane=unit(cross(radial,tangent));
    }
    Vec3 upstream(double lead) const {
        const double mean=lead*speed/a;
        double x=std::asinh(mean/e);
        for (int i=0;i<15;++i) x-=(e*std::sinh(x)-x-mean)/(e*std::cosh(x)-1.);
        return add(mul(radial,a*(e-std::cosh(x))),
                   mul(tangent,-a*std::sqrt(e*e-1)*std::sinh(x)));
    }
};

struct Search {
    const Request& req;
    const std::function<void()>& budget;
    orbit::WorldSpec spec;
    std::vector<orbit::BodySpec> bodies;
    std::map<std::string,std::size_t> ids;
    std::unique_ptr<orbit::World> ephemeris;
    std::string center;
    std::size_t examined{};
    double horizon{};
    explicit Search(const Request& r,const std::function<void()>& timer)
        : req(r), budget(timer), spec(r.environment) {
        check(spec.mode==orbit::Mode::Rail && !spec.rail_sha256.empty(),"Expected a pinned Rail");
        check(r.now>=0 && r.departure>r.now && r.flight>=600. && std::isfinite(r.flight) && r.coverage>r.departure &&
              std::isfinite(r.coverage) && r.altitude>r.craft.radius_m && std::isfinite(r.altitude) &&
              r.origin!=r.target && r.via.size()<=6 && (!r.auto_via || r.via.empty()) &&
              r.exhaust>0. && std::isfinite(r.exhaust) && r.thrust>0. && std::isfinite(r.thrust) &&
              r.dry>0. && r.craft.inertial_mass_kg>r.dry &&
              r.craft.gravity_mass_kg==0.,"Invalid transfer request");
        spec.initial_time_s=r.now;
        spec.contacts=false;
        spec.window_s=r.coverage+1.;
        ephemeris=std::make_unique<orbit::World>(spec);
        bodies=ephemeris->specification();
        for (std::size_t i=0;i<bodies.size();++i) ids.emplace(bodies[i].id,i);
        horizon=ephemeris->advance_to(r.coverage).time_s;
        check(horizon>r.departure && ids.count(r.origin) && ids.count(r.target),"Missing transfer ephemeris");
        const bool local=r.origin=="jupiter" || r.origin=="sun" ||
                         (r.origin=="earth" && (r.target=="moon" || !ids.count("sun")));
        center=local ? r.origin : "sun";
        check(ids.count(center) && mu(center)>0. && mu(r.origin)>0. && mu(r.target)>0.,"Missing transfer masses");
        spec.window_s=4.*day;
    }
    double mu(const std::string& id) const { return G*bodies.at(ids.at(id)).gravity_mass_kg; }
    double radius(const std::string& id) const { return bodies.at(ids.at(id)).radius_m+req.altitude; }
    Row at(const std::string& id,double time) const {
        const auto states=ephemeris->sample({time});
        return relative(states.front().at(ids.at(id)),states.front().at(ids.at(center)));
    }

    std::vector<std::vector<std::string>> paths() const {
        std::vector<std::vector<std::string>> result;
        if (!req.auto_via) {
            auto path=req.via;
            path.push_back(req.target);
            for (std::size_t i=0;i<path.size();++i)
                check(ids.count(path[i]) && path[i]!=center && mu(path[i])>0. &&
                      path[i]!=(i ? path[i-1] : req.origin),"Missing or repeated body on route");
            result.push_back(std::move(path));
        } else {
            std::vector<std::string> options=center=="jupiter" ?
                std::vector<std::string>{"io","europa","ganymede","callisto"} :
                std::vector<std::string>{"venus","mars","mercury","earth","jupiter","saturn"};
            for (const auto& a:options) {
                if (!ids.count(a) || a==center || a==req.target || a==req.origin || mu(a)<=0.) continue;
                result.push_back({a,req.target});
                for (const auto& b:options)
                    if (ids.count(b) && b!=center && b!=a && b!=req.target && mu(b)>0.)
                        result.push_back({a,b,req.target});
            }
        }
        check(!result.empty(),"No intermediate bodies available");
        return result;
    }

    Route score(const std::vector<std::string>& path, const Row& parking, double departure,
                double duration,double shift) const {
        Route route;
        route.departure=departure;
        double now=departure;
        auto state=center==req.origin ? parking : at(req.origin,departure);
        for (std::size_t i=0;i<path.size();++i) {
            const auto& id=path[i];
            const double fraction=(i+1.)/path.size();
            const double t=departure+duration*(fraction+shift*fraction*(1.-fraction));
            const auto target=at(id,t);
            const auto arc=lambert(pos(state),pos(target),cross(pos(state),vel(state)),t-now,mu(center));
            auto delta=sub(arc.leave,vel(state));
            if (i==0) {
                if (center!=req.origin) delta=sub(escape(pos(parking),delta,mu(req.origin)),vel(parking));
                route.initial=delta;
                route.cost=length(delta);
                const auto v=add(vel(parking),delta);
                // A descending injection must not enter the primary before departure.
                if (dot(pos(parking),v)<0.) {
                    const auto r=pos(parking),h=cross(r,v);
                    const double g=mu(req.origin);
                    const double ecc=length(sub(mul(cross(v,h),1./g),unit(r)));
                    check(dot(h,h)/g/(1.+ecc)>radius(req.origin)-req.altitude+req.craft.radius_m,
                          "Injection intersects primary");
                }
            } else {
                auto& previous=route.legs.back();
                previous.outgoing=delta;
                const auto vin=length(previous.incoming),vout=length(delta);
                const auto turn=std::acos(std::clamp(dot(unit(previous.incoming),unit(delta)),-1.,1.));
                const double available=2.*std::asin(1./(1.+radius(previous.id)*vin*vin/mu(previous.id)));
                route.cost+=std::hypot(vout-vin,2.*vin*std::sin(std::abs(turn-available)/2.));
            }
            route.legs.push_back({id,t,sub(arc.arrive,vel(target)),{}});
            state=target;
            now=t;
        }
        if (req.capture) {
            const double vc=std::sqrt(mu(req.target)/radius(req.target));
            route.cost+=std::hypot(length(route.legs.back().incoming),std::sqrt(2.)*vc)-vc;
        }
        return route;
    }

    std::vector<Route> candidates() {
        const auto paths_to_try=paths();
        auto pilot=req.craft;
        orbit::World parking_world(spec,{pilot});
        const auto current=parking_world.state().rows;
        const auto local=relative(current.back(),current.at(ids.at(req.origin)));
        const double axis=1./(2./length(pos(local))-dot(vel(local),vel(local))/mu(req.origin));
        check(axis>0. && std::isfinite(axis),"Expected a bound parking orbit");
        const double period=std::min(12.*day,2.*pi*std::sqrt(axis*axis*axis/mu(req.origin)));
        std::vector<Route> options;
        const int phases=req.optimize ? 64 : 0;
        for (int phase=0;phase<=phases;++phase) {
            budget();
            const double departure=req.departure+(req.finite ? std::min(600.,.1*period) : 0.)+
                                   (phases ? period*phase/phases : 0.);
            if (departure+.75*req.flight>horizon) break;
            parking_world.advance_to(departure);
            const auto states=parking_world.state().rows;
            const auto parking=relative(states.back(),states.at(ids.at(req.origin)));
            for (const auto& path:paths_to_try) {
                const int spread=req.optimize && path.size()>1 ? 2 : 0;
                for (int shift=-spread;shift<=spread;++shift) {
                    const int limit=req.optimize ? 2 : 0;
                    for (int span=-limit;span<=limit;++span) {
                        const double duration=req.flight*(1.+.08*span);
                        if (departure+duration>horizon) continue;
                        ++examined;
                        try {
                            options.push_back(score(path,parking,departure,duration,shift*.32));
                        } catch (const std::invalid_argument&) {}
                    }
                }
            }
        }
        std::stable_sort(options.begin(),options.end(),[](const auto& a,const auto& b){return a.cost<b.cost;});
        check(!options.empty(),"No transfer windows within coverage");
        return options;
    }

    Action action(double at,Vec3 dv,double& mass,bool brake=false) const {
        const double size=length(dv);
        const double x=size/req.exhaust, fraction=-std::expm1(-x);
        const double used=mass*fraction;
        check(size>0. && std::isfinite(size) && mass-used>=req.dry,"Insufficient transfer mass");
        mass-=used;
        if (!req.finite) return {at,0.,dv};
        const double dt=used*req.exhaust/(req.thrust*(1.-1.e-8));
        const double center=x<.001 ? .5+x*(1./12.-x*x/720.) : 1./fraction-1./x;
        const double start=at-(brake ? 1. : center)*dt;
        const double duration=(brake ? at : start+dt)-start;
        check(start>=req.departure && duration>0. && (!brake || start+duration<=at),
              "Cannot fit finite departure or insertion in this window");
        const double thrust=used*req.exhaust/duration;
        check(thrust<=req.thrust,"Transfer exceeds rated thrust");
        return {start,duration,mul(unit(dv),thrust)};
    }

    // Simultaneous probes are zero-gravitational-mass overlay particles.
    // Computing an entire finite-difference matrix per SDK call also shares
    // the verified Rail mapping across all the probes of that iteration.
    using Actions = std::vector<Action>;
    std::vector<Row> propagate(const std::vector<Actions>& batch,double t,const std::string& target) const {
        budget();
        std::vector<orbit::BodySpec> ships;
        std::vector<orbit::Input> inputs;
        for (const auto& commands:batch) {
            auto b=req.craft;
            b.id="_probe_"+std::to_string(ships.size());
            b.mass_stages.clear();
            b.inertia_kg_m2.reset();
            b.angular_velocity_rad_s={};
            b.shape_center_m={};
            ships.push_back(b);
            double mass=b.inertial_mass_kg;
            for (const auto& command:commands) {
                if (command.duration_s==0.) {
                    mass*=std::exp(-length(command.vector)/req.exhaust);
                    inputs.emplace_back(orbit::Impulse{b.id,command.time_s,command.vector,mass});
                } else {
                    orbit::Force f;
                    f.body_id=b.id;
                    f.start_s=command.time_s;
                    f.duration_s=command.duration_s;
                    f.vector=command.vector;
                    const double rate=-length(f.vector)/req.exhaust;
                    f.mass_kg=orbit::Polynomial{mass,rate,0.};
                    inputs.emplace_back(f);
                    mass+=rate*f.duration_s;
                }
            }
        }
        orbit::World world(spec,std::move(ships));
        world.schedule_many(inputs);
        check(world.advance_to(t).time_s==t,"Transfer outside Rail coverage");
        const auto state=world.state();
        std::vector<Row> result;
        for (std::size_t i=0;i<batch.size();++i)
            result.push_back(relative(state.rows.at(bodies.size()+i),state.rows.at(ids.at(target))));
        budget();
        return result;
    }

    // Correct one departure (three position residuals) or a pair of powered
    // maneuvers (position and velocity). Dampen a step when a close encounter
    // magnifies the proposed update instead of accepting a larger miss.
    template<class Make, class Cost>
    Row refine(const Leg& leg,double when,double span,Row& solution,int n,double tolerance,
               Make make,Cost cost) const {
        double last=1.e100;
        Row previous{};
        for (int iter=0;iter<12;++iter) {
            std::vector<Actions> probes{make(solution)};
            Row step{};
            for (int j=0;j<n;++j) {
                Row x=solution;
                step[j]=j<3 ? std::clamp(2./span,1.e-6,.0002) : .001;
                x[j]+=step[j];
                probes.push_back(make(x));
            }
            const auto results=propagate(probes,when,leg.id);
            Row residual=cost(results[0]);
            const double miss=std::hypot(length(pos(residual)),length(vel(residual)));
            if (miss<=tolerance) return results[0];
            if (miss>last) {
                for (int j=0;j<n;++j) solution[j]=(solution[j]+previous[j])*.5;
                continue;
            }
            Matrix jac{};
            for (int j=0;j<n;++j) {
                const auto error=cost(results[j+1]);
                for (int i=0;i<n;++i) jac[i][j]=(error[i]-residual[i])/step[j];
            }
            const auto delta=correction(jac,residual,n);
            previous=solution;
            last=miss;
            for (int j=0;j<n;++j) solution[j]-=delta[j];
        }
        throw std::invalid_argument("Encounter differential correction failed");
    }

    Solution shoot(const Route& route) const {
        Solution result;
        result.candidates=examined;
        double mass=req.craft.inertial_mass_kg;
        double leave=route.departure;
        Row x=row(route.initial);
        for (std::size_t i=0;i<route.legs.size();++i) {
            const auto& leg=route.legs[i];
            const bool terminal=i+1==route.legs.size();
            const double r=radius(leg.id),g=mu(leg.id);
            if (i) {
                // Coast through the flyby under the unmodified gravity model.
                // Only after leaving the encounter is a correction allowed.
                const double last=route.legs[i-1].at;
                leave=last+.2*(leg.at-last);
                const auto state=propagate({result.commands},leave,center).front();
                const auto target=at(leg.id,leg.at);
                const auto arc=lambert(pos(state),pos(target),cross(pos(state),vel(state)),
                                       leg.at-leave,mu(center));
                x=row(sub(arc.leave,vel(state)));
            }
            const double span=leg.at-leave;
            const Approach approach(leg,g,r);
            const auto make=[&](Row dv) {
                double remaining=mass;
                auto commands=result.commands;
                commands.push_back(action(leave,pos(dv),remaining));
                if (length(vel(dv))>0.) commands.push_back(action(leg.at,vel(dv),remaining,true));
                return commands;
            };
            // Aim upstream first. This avoids sending a center-directed
            // Lambert guess through a near singularity during differentiation.
            for (double lead : {std::min(.08*span,2.*day),std::min(.03*span,3600.)}) {
                const auto goal=approach.upstream(lead);
                refine(leg,leg.at-lead,span,x,3,std::max(20.,.2*lead),make,
                       [&](Row s){return row(sub(pos(s),goal));});
            }
            const auto before=refine(leg,leg.at,span,x,3,25.,make,[&](Row s) {
                const auto p=pos(s);
                return Row{length(p)-r,dot(p,unit(vel(s))),dot(p,approach.plane),0.,0.,0.};
            });
            check(dot(pos(before),approach.radial)>0.,"Wrong flyby branch");
            if (terminal && req.capture) {
                const auto p=pos(before);
                const auto tangent=unit(cross(cross(p,vel(before)),p));
                const auto speed=mul(tangent,std::sqrt(g/r));
                x=row(pos(x),sub(speed,vel(before)));
                if (req.finite) {
                    const auto goal=row(mul(unit(p),r),speed);
                    refine(leg,leg.at,span,x,6,5.,make,[&](Row s) {
                        return row(sub(pos(s),pos(goal)),mul(sub(vel(s),vel(goal)),200.));
                    });
                }
            }
            auto departure=action(leave,pos(x),mass);
            check(departure.time_s>=req.departure &&
                  (!i || departure.time_s>=route.legs[i-1].at+.1*(leg.at-route.legs[i-1].at)) &&
                  departure.time_s+departure.duration_s<leg.at,"Burn overlaps the encounter");
            result.commands.push_back(departure);
            if (terminal && req.capture) {
                auto arrival=action(leg.at,vel(x),mass,true);
                check(arrival.time_s>=departure.time_s+departure.duration_s,"Overlapping arrival");
                result.commands.push_back(arrival);
            }
            result.visits.push_back({leg.id,leg.at,r,std::min(span*.04,7200.)});
        }
        return result;
    }
};
} // namespace

Solution solve(const Request& request,const std::function<void()>& budget) {
    Search search(request,budget);
    const auto options=search.candidates();
    std::size_t tries=0;
    std::string reason;
    // Keep distinct flyby paths in the short list before retrying nearby
    // dates of the cheapest path.
    std::set<std::vector<std::string>> tried;
    std::set<std::size_t> done;
    for (int pass=0;pass<2;++pass) {
        for (std::size_t i=0;i<options.size() && tries<4;++i) {
            const auto& route=options[i];
            std::vector<std::string> ids;
            for (const auto& leg:route.legs) ids.push_back(leg.id);
            if (pass==0 && !tried.insert(ids).second) continue;
            if (!done.insert(i).second) continue;
            ++tries;
            try { return search.shoot(route); }
            catch (const std::invalid_argument& e) { reason=e.what(); }
        }
    }
    throw std::invalid_argument("No converged trajectory in the search budget: "+reason);
}
} // namespace orbit_planner
